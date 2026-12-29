defmodule HalC2.Orchestration.DelegationTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias HalC2.Orchestration.{Delegation, LimitRecovery, Recovery}
  alias HalC2.Patch
  alias HalC2.Projection.PullRequests, as: Links
  alias HalC2.StreamState

  @moduletag :tmp_dir
  @at "2026-09-23T10:00:00.000Z"

  setup %{tmp_dir: dir} do
    start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
    start_supervised!(HalC2.Streams)
    start_supervised!(HalC2.Shell)

    for name <- [
          HalC2.Codex.Registry,
          HalC2.Claude.Registry,
          HalC2.Acp.Registry,
          HalC2.Pi.Registry
        ],
        do: start_supervised!({Registry, keys: :unique, name: name}, id: name)

    start_supervised!({Registry, keys: :duplicate, name: HalC2.Orchestration.Delegation.Waits},
      id: HalC2.Orchestration.Delegation.Waits
    )

    on_exit(fn -> Application.delete_env(:hal_c2, :delegation_hook) end)
    :ok
  end

  # Called by the code under test at its stages (`hook/2` in Delegation).
  def hook(fun, stage, id), do: fun.(stage, id)

  defp hook_with(fun),
    do: Application.put_env(:hal_c2, :delegation_hook, {__MODULE__, :hook, [fun]})

  # Has `act` happen while this test's own process is on its way to stream `id`, between
  # two steps of the code under test: once, the first time `act` answers true.
  defp meanwhile(id, act),
    do: HalC2.Test.Env.put_app(:streams_hook, {__MODULE__, :on_the_way, [self(), id, act]})

  def on_the_way(test, id, act, :ensured, id) when test == self() do
    unless Process.put(:on_the_way, true) do
      acted? = act.()
      Process.put(:on_the_way, acted?)
    end
  end

  def on_the_way(_test, _id, _act, _stage, _stream_id), do: :ok

  defp thread(id, extra \\ %{}) do
    {"thread", id,
     %{
       "s" =>
         Map.merge(
           %{"id" => id, "title" => id, "createdAt" => @at, "updatedAt" => @at},
           extra
         )
     }}
  end

  defp run(id, ordinal, status, extra \\ %{}) do
    {"run", id,
     %{
       "s" =>
         Map.merge(
           %{"id" => id, "ordinal" => ordinal, "status" => status, "requestedAt" => @at},
           extra
         )
     }}
  end

  # A parent working on `pr` with one task running in child `c`; the child has a
  # run in `child_status`.
  defp delegate(child_status, task_extra \\ %{}) do
    task =
      Map.merge(
        %{
          "id" => "task",
          "origin" => "app_owned",
          "childThreadId" => "c",
          "completionWake" => "always",
          "completionDelivery" => %{"state" => "pending", "observedByRunId" => nil},
          "status" => "running",
          "runId" => "pr",
          "startedAt" => @at
        },
        task_extra
      )

    {:ok, _} =
      HalC2.Streams.commit("p", :thread, [
        thread("p", %{"runtimeMode" => "full-access", "interactionMode" => "default"}),
        run("pr", 1, "running"),
        {"subagent", task["id"], %{"s" => task}},
        {"node", task["id"],
         %{"s" => %{"id" => task["id"], "kind" => "subagent", "status" => "running"}}},
        {"turn-item", "turn-item:subagent:" <> task["id"],
         %{
           "s" => %{
             "id" => "turn-item:subagent:" <> task["id"],
             "nodeId" => task["id"],
             "ordinal" => 1,
             "type" => "subagent",
             "status" => "running"
           }
         }}
      ])

    {:ok, _} =
      HalC2.Streams.commit("c", :thread, [
        thread("c", %{
          "lineage" => %{"relationshipToParent" => "subagent", "parentThreadId" => "p"}
        }),
        run("cr", 1, child_status, completed(child_status))
        | preparation(child_status)
      ])

    :ok
  end

  # A run waiting on its worktree has the "Preparing workspace" item the MC gives it.
  defp preparation("preparing"),
    do: [
      {"turn-item", "turn-item:workspace-preparation:cr",
       %{
         "s" => %{
           "id" => "turn-item:workspace-preparation:cr",
           "runId" => "cr",
           "ordinal" => 1,
           "type" => "command_execution",
           "status" => "running"
         }
       }}
    ]

  defp preparation(_status), do: []

  defp completed(status) when status in ["running", "queued"], do: %{}
  defp completed(_), do: %{"completedAt" => @at}

  defp end_child(status) do
    _ =
      HalC2.Streams.transact("c", :thread, fn state ->
        {[
           HalC2.Orchestration.upsert(state, "run", "cr", fn run ->
             Map.merge(run, %{"status" => status, "completedAt" => @at})
           end)
         ], :ok}
      end)

    :ok
  end

  defp task(id \\ "task") do
    "p"
    |> HalC2.Streams.ensure()
    |> HalC2.Streams.Server.state()
    |> StreamState.get("subagent")
    |> Map.get(id)
  end

  defp item do
    "p"
    |> HalC2.Streams.ensure()
    |> HalC2.Streams.Server.state()
    |> StreamState.get("turn-item")
    |> Map.get("turn-item:subagent:task")
  end

  # The reset of the limits below, well ahead of any clock a test runs on.
  @reset "2099-01-01T07:00:00.000Z"

  # Run `run_id` of the child ended on a usage limit the provider named the reset of.
  defp limit(run_id, ordinal \\ 1, reset \\ @reset) do
    failure = %{
      "class" => "usage_limit",
      "message" => "You've hit your limit",
      "resetAt" => reset
    }

    {:ok, _} =
      HalC2.Streams.commit("c", :thread, [
        run(run_id, ordinal, "failed", %{
          "completedAt" => @at,
          "rootNodeId" => "root:" <> run_id,
          "failure" => failure["message"]
        }),
        {"turn-item", "turn-item:limit:" <> run_id,
         %{
           "s" => %{
             "id" => "turn-item:limit:" <> run_id,
             "runId" => run_id,
             "nodeId" => "root:" <> run_id,
             "ordinal" => ordinal * 10,
             "type" => "error",
             "status" => "failed",
             "failure" => failure
           }
         }}
      ])

    :ok
  end

  # The child's continuation ran and ended `status`, its answer "All done.".
  defp resumed(status) do
    {:ok, _} =
      HalC2.Streams.commit("c", :thread, [
        run("cr2", 2, status, %{"completedAt" => "2099-01-01T07:05:00.000Z"}),
        {"message", "answer",
         %{
           "s" => %{
             "id" => "answer",
             "runId" => "cr2",
             "role" => "assistant",
             "text" => "All done.",
             "createdAt" => "2099-01-01T07:04:00.000Z"
           }
         }}
      ])

    :ok
  end

  defp settings(change) do
    {settings, version} = HalC2.Settings.get()
    {:ok, _} = HalC2.Settings.put(Map.merge(settings, change), version)
    :ok
  end

  defp woken?(id \\ "task") do
    "p"
    |> HalC2.Streams.ensure()
    |> HalC2.Streams.Server.state()
    |> StreamState.get("message")
    |> Map.has_key?("message:delegate-result:" <> id)
  end

  # The Claude side of it is `prop/hal_c2/claude_goal_prop_test.exs`.
  describe "a Claude goal held for a delegated task" do
    # The run that delegated has ended early, its goal held for the task.
    setup do
      delegate("running")

      commit_goal([
        thread("p", %{
          "runtimeMode" => "full-access",
          "interactionMode" => "default",
          "modelSelection" => %{"instanceId" => "claudeAgent", "model" => "claude-opus-4-6"},
          "activeProviderThreadId" => "pt"
        }),
        run("pr", 1, "completed", %{"completedAt" => @at}),
        {"provider-thread", "pt",
         %{
           "s" => %{
             "id" => "pt",
             "providerInstanceId" => "claudeAgent",
             "goal" => %{"objective" => "ship it", "status" => "active", "checks" => 0},
             "goalHeldAfter" => "pr"
           }
         }}
      ])
    end

    test "waits for the task's result, which goes on with it" do
      refute Delegation.goal_waits?(state("p"))
      end_child("completed")
      Delegation.report("c", "cr", "completed")
      assert woken?()
      assert goal_messages() == []
    end

    test "goes on once when the task ends with no result to come" do
      no_result()
      assert Delegation.goal_waits?(state("p"))
      assert Delegation.owes?(state("p"))

      Delegation.flush_pending("p")
      assert [%{"text" => text, "createdBy" => "system"}] = goal_messages()
      assert text =~ "Go on with the goal"
      refute Delegation.goal_waits?(state("p"))
      refute Delegation.owes?(state("p"))

      # Whatever comes of that turn.
      %{"id" => run_id} = Enum.find(runs(), &(&1["ordinal"] == 2))
      commit_goal([run(run_id, 2, "failed", %{"completedAt" => @at})])
      Delegation.flush_pending("p")
      assert [_only] = goal_messages()
    end

    test "is not lost to a turn in between, such as one that asked for its state" do
      for {status, ordinal} <- [{"completed", 2}, {"failed", 3}],
          do: commit_goal([run("look-#{ordinal}", ordinal, status, %{"completedAt" => @at})])

      no_result()
      assert Delegation.goal_waits?(state("p"))
      commit_goal([run("look-4", 4, "running")])
      refute Delegation.goal_waits?(state("p"))
    end

    test "is not gone on with once the user stopped the thread" do
      Delegation.stop_wakes("p")
      no_result()
      refute Delegation.goal_waits?(state("p"))
      Delegation.flush_pending("p")
      assert goal_messages() == []
    end

    test "is not gone on with when met, when the thread is archived or on another provider" do
      no_result()

      for {kind, id, fields, back} <- [
            {"provider-thread", "pt", %{"goal" => %{"status" => "complete"}},
             %{"goal" => %{"status" => "active"}}},
            {"provider-thread", "pt", %{"goal" => nil}, %{"goal" => %{"status" => "active"}}},
            {"thread", "p", %{"archivedAt" => @at}, %{"archivedAt" => nil}},
            {"thread", "p", %{"modelSelection" => %{"instanceId" => "codex"}},
             %{"modelSelection" => %{"instanceId" => "claudeAgent"}}}
          ] do
        commit_goal([{kind, id, %{"s" => fields}}])
        refute Delegation.goal_waits?(state("p"))
        commit_goal([{kind, id, %{"s" => back}}])
        assert Delegation.goal_waits?(state("p"))
      end
    end

    test "goes on without a result whose wake the user took out of the queue" do
      end_child("completed")
      commit_goal([run("busy", 2, "running")])
      Delegation.report("c", "cr", "completed")
      assert %{"id" => wake} = Enum.find(runs(), &(&1["status"] == "queued"))
      commit_goal([run("busy", 2, "completed", %{"completedAt" => @at})])
      refute Delegation.goal_waits?(state("p"))

      commit_goal([{"run", wake, %{"s" => %{"status" => "cancelled"}}}])
      assert Delegation.goal_waits?(state("p"))
    end

    test "hears from a child deleted before it reported how its last run ended" do
      end_child("completed")
      delete_child()
      assert task()["status"] == "completed"
      assert woken?()
      assert goal_messages() == []
    end

    test "goes on without a task whose thread was deleted before it ran" do
      {:ok, _} = HalC2.Streams.commit("c", :thread, [{"run", "cr", HalC2.Patch.delete()}])
      assert Delegation.wake_due?("p")
      delete_child()

      assert task()["status"] == "failed"
      assert Delegation.goal_waits?(state("p"))
      Delegation.flush_pending("p")
      assert [_one] = goal_messages()
    end

    defp delete_child do
      deleted = %{"s" => %{"deletedAt" => @at}}
      {:ok, _} = HalC2.Streams.commit("c", :thread, [{"thread", "c", deleted}])
      Delegation.child_gone("c")
    end

    defp runs, do: StreamState.list(state("p"), "run")

    defp no_result do
      delivery = Map.put(task()["completionDelivery"], "state", "disposed")

      commit_goal([
        {"subagent", "task",
         %{"s" => %{"status" => "cancelled", "completionDelivery" => delivery}}}
      ])
    end

    defp goal_messages do
      Enum.filter(
        StreamState.list(state("p"), "message"),
        &String.starts_with?(&1["id"], "message:goal-resume:")
      )
    end

    defp state(id), do: HalC2.Streams.state(id)

    defp commit_goal(changes) do
      {:ok, _} = HalC2.Streams.commit("p", :thread, changes)
      :ok
    end
  end

  # What a Codex goal pauses for (`HalC2.Codex.ThreadRuntime`).
  describe "a result still to wake its caller" do
    test "is due while the task runs or its result waits to be sent, not once the caller has it" do
      delegate("running")
      assert Delegation.wake_due?("p")
      refute Delegation.wake_due?("c")

      for {delivery, due} <- [{"delivered", false}, {"pending", true}, {"acknowledged", false}] do
        delivery = Map.put(task()["completionDelivery"], "state", delivery)
        commit_caller([upsert_caller("subagent", "task", %{"completionDelivery" => delivery})])
        assert Delegation.wake_due?("p") == due
      end
    end

    test "is due in the queue, not in a held queue or an archived thread" do
      delegate("running", %{"completionDelivery" => %{"state" => "delivered"}})

      commit_caller([
        run("wake", 2, "queued", %{"userMessageId" => "m"}),
        {"message", "m", %{"s" => %{"id" => "m", "role" => "user"}}}
      ])

      refute Delegation.wake_due?("p")

      commit_caller([
        upsert_caller("message", "m", %{"delegatedCompletion" => %{"taskIds" => ["task"]}})
      ])

      assert Delegation.wake_due?("p")
      commit_caller([upsert_caller("run", "wake", %{"queueHeld" => true})])
      refute Delegation.wake_due?("p")
      commit_caller([upsert_caller("run", "wake", %{"queueHeld" => false})])
      assert Delegation.wake_due?("p")
      commit_caller([upsert_caller("thread", "p", %{"archivedAt" => @at})])
      refute Delegation.wake_due?("p")
    end

    defp commit_caller(changes), do: {:ok, _} = HalC2.Streams.commit("p", :thread, changes)

    defp upsert_caller(kind, id, fields),
      do: HalC2.Orchestration.upsert(HalC2.Streams.state("p"), kind, id, &Map.merge(&1, fields))
  end

  describe "a task whose child was interrupted at boot" do
    # Recovery reads the sidebar rows: each thread's must be there, a caller's for its
    # task to be reconciled and a child's for its run to be settled. Each stream writes
    # its row on its own debounce, so one row says nothing of another.
    defp boot(ids \\ ["p", "c"]) do
      for id <- ids, do: :ok = HalC2.Streams.flush_shell(id)
      settled = Recovery.run()
      assert task()["status"] == "running"
      assert item()["status"] == "running"
      Recovery.continue()
      settled
    end

    # hal-c2#3649: its caller's turn may be over, waiting for a result nothing else sends.
    test "is interrupted, with its timeline item, and wakes its caller when the project does not continue it" do
      delegate("running")
      assert "c" in boot()

      assert %{"status" => "interrupted", "completionDelivery" => %{"state" => "delivered"}} =
               task()

      assert item()["status"] == "interrupted"
      assert woken?()

      # A later boot has nothing left to tell.
      assert Delegation.reconcile("p", false) == 0
    end

    test "wakes nobody on an MC without automatic actions" do
      Application.put_env(:hal_c2, :auto_actions, false)
      on_exit(fn -> Application.delete_env(:hal_c2, :auto_actions) end)
      delegate("running")
      boot()

      assert %{"status" => "interrupted", "completionDelivery" => %{"state" => "disposed"}} =
               task()

      refute woken?()
    end

    # Its caller, a subagent too, is woken: the task that caller works on goes on.
    test "leaves the task its caller works on running" do
      delegate("running")
      open = %{"status" => "running", "id" => "outer"}

      {:ok, _} =
        HalC2.Streams.commit("g", :thread, [
          thread("g", %{"runtimeMode" => "full-access", "interactionMode" => "default"}),
          run("gr", 1, "completed", %{"completedAt" => @at}),
          {"subagent", "outer",
           %{
             "s" =>
               Map.merge(open, %{
                 "origin" => "app_owned",
                 "childThreadId" => "p",
                 "completionWake" => "always",
                 "completionDelivery" => %{"state" => "pending", "observedByRunId" => nil},
                 "runId" => "gr"
               })
           }},
          {"node", "outer", %{"s" => Map.put(open, "kind", "subagent")}}
        ])

      lineage = %{"relationshipToParent" => "subagent", "parentThreadId" => "g"}

      {:ok, _} =
        HalC2.Streams.commit("p", :thread, [{"thread", "p", %{"s" => %{"lineage" => lineage}}}])

      working_provider()
      boot(["g", "p", "c"])

      assert task()["status"] == "interrupted"
      assert woken?()
      state = HalC2.Streams.Server.state(HalC2.Streams.ensure("g"))
      assert StreamState.get(state, "subagent")["outer"]["status"] == "running"
    end
  end

  # The boot holds what waited in the caller's queue, a sibling's result too (review of
  # hal-c2#3718).
  describe "a task whose child was interrupted at boot, its sibling's result held in the queue" do
    # The run that brings the caller the result of `task_id`, and the ids it brings.
    defp wake_of(task_id) do
      state = HalC2.Streams.state("p")

      [message] =
        for message <- StreamState.list(state, "message"),
            task_id in (get_in(message, ["delegatedCompletion", "taskIds"]) || []),
            do: message

      {StreamState.get(state, "run")[message["runId"]], message["delegatedCompletion"]["taskIds"]}
    end

    defp caller_run(id), do: StreamState.get(HalC2.Streams.state("p"), "run")[id]

    test "starts its caller's turn, and what was held follows it" do
      working_provider()
      delegate("running")

      {:ok, _} =
        HalC2.Streams.commit("c2", :thread, [
          thread("c2", %{
            "lineage" => %{"relationshipToParent" => "subagent", "parentThreadId" => "p"}
          }),
          run("c2r", 1, "completed", %{"completedAt" => @at})
        ])

      sibling = task() |> Map.merge(%{"id" => "sibling", "childThreadId" => "c2"})
      node = %{"id" => "sibling", "kind" => "subagent", "status" => "running"}

      {:ok, _} =
        HalC2.Streams.commit("p", :thread, [
          {"subagent", "sibling", %{"s" => sibling}},
          {"node", "sibling", %{"s" => node}},
          # What the user queued before either result.
          {"message", "mine", %{"s" => %{"id" => "mine", "role" => "user", "text" => "Mine"}}},
          run("mine-run", 2, "queued", %{"userMessageId" => "mine", "queuePosition" => 1})
        ])

      Delegation.finished("c2", "c2r", "completed")
      assert {%{"status" => "queued", "id" => held}, ["sibling"]} = wake_of("sibling")

      boot(["p", "c", "c2"])

      assert {%{"status" => status, "id" => woken}, ["task"]} = wake_of("task")
      assert status in ["starting", "running"]
      assert %{"status" => "queued", "queueHeld" => true} = caller_run(held)
      assert %{"status" => "queued", "queueHeld" => true} = caller_run("mine-run")

      # Once that turn completes the sibling's result goes too; the user's message waits.
      {:ok, _} =
        HalC2.Streams.commit("p", :thread, [
          {"run", woken,
           %{"s" => %{"status" => "completed", "startedAt" => @at, "completedAt" => @at}}}
        ])

      HalC2.Orchestration.start_next("p")
      assert caller_run(held)["status"] in ["starting", "running"]
      assert %{"status" => "queued", "queueHeld" => true} = caller_run("mine-run")
    end
  end

  # The MC stopped cleanly: `shut_down/0` interrupts the child before the MC goes, so the
  # boot finds it ended already (review of hal-c2#3718).
  describe "a task whose child a clean stop interrupted" do
    # The next boot reads what the stop settled from the MC's own database.
    setup %{tmp_dir: dir} do
      home = Application.get_env(:hal_c2, :home)
      Application.put_env(:hal_c2, :home, dir)
      on_exit(fn -> Application.put_env(:hal_c2, :home, home) end)
    end

    defp stop_and_boot do
      for id <- ["p", "c"], do: :ok = HalC2.Streams.flush_shell(id)
      :ok = Recovery.shut_down()
      Recovery.run()
      Recovery.continue()
    end

    defp commit_p(entities), do: {:ok, _} = HalC2.Streams.commit("p", :thread, entities)

    test "wakes its caller, whose turn was over and whose row waits on the task" do
      delegate("running")
      commit_p([run("pr", 1, "completed", %{"completedAt" => @at})])
      stop_and_boot()

      assert %{"status" => "interrupted", "completionDelivery" => %{"state" => "delivered"}} =
               task()

      assert woken?()
    end

    # The turn that delegated was rolled back, so the row shows nothing of the task.
    test "wakes its caller, whose row shows no work" do
      delegate("running")

      commit_p([
        run("pr", 1, "rolled_back", %{"completedAt" => @at}),
        {"turn-item", "turn-item:subagent:task", %{"s" => %{"runId" => "pr"}}}
      ])

      :ok = HalC2.Streams.flush_shell("p")
      {"thread", row} = HalC2.Shell.row(node(), "p")
      assert {row["activityRunStatus"], row["runningBackgroundTasks"]} == {nil, []}
      stop_and_boot()

      assert %{"status" => "interrupted", "completionDelivery" => %{"state" => "delivered"}} =
               task()

      assert woken?()
    end

    test "wakes nobody when the child had ended before the stop" do
      delegate("completed")
      commit_p([run("pr", 1, "completed", %{"completedAt" => @at})])
      stop_and_boot()

      assert %{"status" => "completed", "completionDelivery" => %{"state" => "disposed"}} =
               task()

      refute woken?()
    end

    # hal-c2#3760: nothing in the caller's row said that the boot had a task to settle.
    test "settles, and wakes nobody, when its turn was rolled back after the child had ended" do
      delegate("completed")
      roll_back_caller()
      stop_and_boot()

      assert %{"status" => "completed", "completionDelivery" => %{"state" => "disposed"}} =
               task()

      refute woken?()
    end

    # hal-c2#3759: the MC stopped between the end of the caller's move and its telling.
    test "reaches a caller whose move was over when the MC stopped, once" do
      delegate("completed")
      moving(%{"id" => "move", "label" => "desktop"})
      Delegation.finished("c", "cr", "completed")
      assert delivery() == "pending"
      commit_p([{"thread", "p", %{"u" => ["moving"]}}])
      commit_p([run("pr", 1, "completed", %{"completedAt" => @at})])

      stop_and_boot()
      assert delivery() == "delivered"
      assert [_] = messages("message:delegate-result:")

      stop_and_boot()
      assert [_] = messages("message:delegate-result:")
    end

    test "leaves the notice of its held queue to the boot when the caller's move was over" do
      delegate("failed")
      moving(%{"id" => "move", "label" => "desktop"})
      hold_queue()
      Delegation.finished("c", "cr", "failed")
      commit_p([{"thread", "p", %{"u" => ["moving"]}}])
      commit_p([run("pr", 1, "completed", %{"completedAt" => @at})])

      stop_and_boot()
      assert [_] = messages("message:delegate-held:")
      assert task()["status"] == "running"
    end

    # A monitor runs until it is stopped, so the child had ended all the same.
    test "wakes nobody when all the child had left was a monitor" do
      delegate("completed")
      commit_p([run("pr", 1, "completed", %{"completedAt" => @at})])

      monitor = %{
        "id" => "turn-item:monitor",
        "runId" => "cr",
        "ordinal" => 1,
        "type" => "dynamic_tool",
        "toolName" => "Monitor",
        "input" => %{"command" => "tail -f log/dev.log"},
        "status" => "running"
      }

      {:ok, _} =
        HalC2.Streams.commit("c", :thread, [{"turn-item", monitor["id"], %{"s" => monitor}}])

      stop_and_boot()

      assert %{"status" => "completed", "completionDelivery" => %{"state" => "disposed"}} =
               task()

      refute woken?()
    end

    # hal-c2#4184: the user undid the turn, so what it left running was no work of the task's
    # any more: the task had ended before the MC stopped, cancelled, and no stop cut it short.
    for stops <- [[:clean], [:killed], [:killed, :clean]], told <- [true, false] do
      @tag stops: stops, told: told
      test "ends once as cancelled when the child's only turn was rolled back, its command left running (#{inspect(stops)}, #{if told, do: "told", else: "the end lost"})",
           %{stops: stops, told: told} do
        delegate("completed")
        commit_p([run("pr", 1, "completed", %{"completedAt" => @at})])
        commit_c([left_running("cr")])
        Delegation.finished("c", "cr", "completed")
        assert task()["status"] == "running"

        commit_c([{"run", "cr", %{"s" => %{"status" => "rolled_back"}}}])
        # The rewind's own report, which the caller hears of as it asked, or the MC stopped
        # before it.
        if told, do: Delegation.report("c", nil, "rolled_back")
        for id <- ["p", "c"], do: :ok = HalC2.Streams.flush_shell(id)

        for how <- stops do
          if how == :clean, do: :ok = Recovery.shut_down()
          Recovery.run()
        end

        Recovery.continue()

        delivery = if told, do: "delivered", else: "disposed"

        assert %{"status" => "cancelled", "completionDelivery" => %{"state" => ^delivery}} =
                 task()

        assert length(messages("message:delegate-result:")) == if(told, do: 1, else: 0)
      end
    end

    # Review of hal-c2#3718: only the child the stop cut short has the boot look at this
    # caller, whose row shows no work; its other child had ended before the stop.
    test "wakes its caller for the child cut short, not for one that had ended before the stop" do
      delegate("running")
      roll_back_caller()
      ended_sibling()
      stop_and_boot()

      assert %{"status" => "interrupted", "completionDelivery" => %{"state" => "delivered"}} =
               task()

      assert %{"status" => "completed", "completionDelivery" => %{"state" => "disposed"}} =
               task("sibling")

      assert woken?()
      refute woken?("sibling")
    end

    # Review of hal-c2#3718: what the first boot found went with it when the MC stopped
    # again before `continue/0`.
    test "wakes its caller, whose row shows no work, when the MC stops again as it boots" do
      delegate("running")
      roll_back_caller()
      :ok = Recovery.shut_down()
      Recovery.run()
      Recovery.run()
      Recovery.continue()

      assert %{"status" => "interrupted", "completionDelivery" => %{"state" => "delivered"}} =
               task()

      assert woken?()
    end

    test "wakes that caller when the MC, killed, is stopped cleanly as it boots" do
      delegate("running")
      roll_back_caller()
      Recovery.run()
      :ok = Recovery.shut_down()
      Recovery.run()
      Recovery.continue()

      assert %{"status" => "interrupted"} = task()
      assert woken?()
    end

    # The cancelled message was the child's latest run, so the second boot took it for how
    # the task ended, before the stop, and told nobody.
    test "wakes its caller when the MC stops again as it boots, a message queued for the child cancelled" do
      delegate("running")

      {:ok, _} =
        HalC2.Streams.commit("c", :thread, [
          run("queued", 2, "cancelled", %{"completedAt" => @at})
        ])

      for id <- ["p", "c"], do: :ok = HalC2.Streams.flush_shell(id)
      Recovery.run()
      Recovery.run()
      Recovery.continue()
      assert %{"completionDelivery" => %{"state" => "delivered"}} = task()
      assert woken?()
    end

    # hal-c2#3909: the child's own turn was over, and only what it left at its provider kept
    # the task open, which the restart ended.
    for status <- ~w(completed interrupted failed cancelled), how <- [:clean, :killed] do
      @tag status: status, how: how
      test "wakes its caller when the restart (#{how}) ended a provider's subagent the child's #{status} turn had left",
           %{status: status, how: how} do
        delegate(status)
        commit_c([{"run", "cr", %{"s" => %{"startedAt" => @at}}}, native_subagent("cr")])
        Delegation.finished("c", "cr", status)
        assert task()["status"] == "running"
        for id <- ["p", "c"], do: :ok = HalC2.Streams.flush_shell(id)

        if how == :clean, do: :ok = Recovery.shut_down()
        Recovery.run()
        Recovery.continue()

        ended = if status == "completed", do: "interrupted", else: status
        assert %{"status" => ^ended, "completionDelivery" => %{"state" => "delivered"}} = task()
        assert [_once] = messages("message:delegate-result:")
      end
    end

    defp native_subagent(run_id) do
      item = %{
        "id" => "turn-item:native",
        "runId" => run_id,
        "ordinal" => 1,
        "type" => "subagent",
        "prompt" => "List the modules in lib",
        "status" => "running"
      }

      {"turn-item", item["id"], %{"s" => item}}
    end

    defp left_running(run_id) do
      item = %{
        "id" => "turn-item:command",
        "runId" => run_id,
        "ordinal" => 1,
        "type" => "command_execution",
        "input" => "mix test",
        "status" => "running"
      }

      {"turn-item", item["id"], %{"s" => item}}
    end

    # The turn that delegated was rolled back, so the caller's row shows nothing of its tasks.
    defp roll_back_caller do
      commit_p([
        run("pr", 1, "rolled_back", %{"completedAt" => @at}),
        {"turn-item", "turn-item:subagent:task", %{"s" => %{"runId" => "pr"}}}
      ])

      for id <- ["p", "c"], do: :ok = HalC2.Streams.flush_shell(id)
    end

    # Another task of the caller, whose child `c2` ended without its end reaching the caller.
    defp ended_sibling do
      {:ok, _} =
        HalC2.Streams.commit("c2", :thread, [
          thread("c2", %{
            "lineage" => %{"relationshipToParent" => "subagent", "parentThreadId" => "p"}
          }),
          run("c2r", 1, "completed", %{"completedAt" => @at})
        ])

      node = %{"id" => "sibling", "kind" => "subagent", "status" => "running"}
      sibling = Map.merge(task(), %{"id" => "sibling", "childThreadId" => "c2"})
      commit_p([{"subagent", "sibling", %{"s" => sibling}}, {"node", "sibling", %{"s" => node}}])
      for id <- ["p", "c2"], do: :ok = HalC2.Streams.flush_shell(id)
    end

    test "waits on a child the boot asks to continue" do
      continue = {HalC2.Upgrade, :continue_threads}
      HalC2.PersistentTerm.put(continue, true)
      on_exit(fn -> :persistent_term.erase(continue) end)
      start_supervised!(HalC2.Orchestration.Effects)
      working_provider()
      delegate("running")
      commit_p([run("pr", 1, "completed", %{"completedAt" => @at})])

      {:ok, _} =
        HalC2.Streams.commit("c", :thread, [
          {"run", "cr", %{"s" => %{"providerThreadId" => "ct"}}},
          {"provider-thread", "ct",
           %{"s" => %{"id" => "ct", "nativeThreadRef" => %{"nativeId" => "native"}}}}
        ])

      stop_and_boot()

      :ok = HalC2.Orchestration.Effects.drain("c")

      assert [%{"status" => "interrupted"}, %{"id" => id}] =
               "c" |> HalC2.Streams.state() |> StreamState.list("run")

      assert id != "cr"
      assert %{"status" => "running"} = task()
      refute woken?()
    end

    test "is continued when the MC stops again as it boots" do
      continue = {HalC2.Upgrade, :continue_threads}
      HalC2.PersistentTerm.put(continue, true)
      on_exit(fn -> :persistent_term.erase(continue) end)
      start_supervised!(HalC2.Orchestration.Effects)
      working_provider()
      delegate("running")
      commit_p([run("pr", 1, "completed", %{"completedAt" => @at})])

      {:ok, _} =
        HalC2.Streams.commit("c", :thread, [
          {"run", "cr", %{"s" => %{"providerThreadId" => "ct"}}},
          {"provider-thread", "ct",
           %{"s" => %{"id" => "ct", "nativeThreadRef" => %{"nativeId" => "native"}}}}
        ])

      for id <- ["p", "c"], do: :ok = HalC2.Streams.flush_shell(id)
      Recovery.run()
      stop_and_boot()
      :ok = HalC2.Orchestration.Effects.drain("c")
      # A later boot finds nothing of it left to do.
      assert HalC2.Store.meta(HalC2.Store.home_path(), "recovery:shutdown") == nil

      assert [%{"status" => "interrupted"}, %{"id" => id}] =
               "c" |> HalC2.Streams.state() |> StreamState.list("run")

      assert id != "cr"
      assert %{"status" => "running"} = task()
      refute woken?()
    end
  end

  # Review of hal-c2#2412: the Stop's mark (`stopRequestedAt`) outlived the Stop, so every
  # later boot finished that Stop again.
  describe "the mark of the caller's Stop" do
    defp mark_stop,
      do:
        {:ok, _} =
          HalC2.Streams.commit("p", :thread, [
            {"subagent", "task", %{"s" => %{"stopRequestedAt" => @at}}}
          ])

    defp child_run(id) do
      "c"
      |> HalC2.Streams.ensure()
      |> HalC2.Streams.Server.state()
      |> StreamState.get("run")
      |> Map.get(id)
    end

    test "is cleared by the Stop's cancel, and a later boot does no Stop work" do
      Application.put_env(:hal_c2, :auto_actions, false)
      on_exit(fn -> Application.delete_env(:hal_c2, :auto_actions) end)
      delegate("running")
      # As `stop_delegated/1` does: the mark, then the cancel.
      mark_stop()
      assert {:ok, %{"status" => "cancelled"}} = Delegation.cancel("p", "task")
      refute Map.has_key?(task(), "stopRequestedAt")

      # A run of the child from before the Stop, which a boot finishing the Stop cancels.
      {:ok, _} =
        HalC2.Streams.commit("c", :thread, [
          run("cq", 2, "queued", %{"createdAt" => "2026-09-23T09:00:00.000Z"})
        ])

      for id <- ["p", "c"], do: :ok = HalC2.Streams.flush_shell(id)
      Recovery.run()
      Recovery.continue()

      assert child_run("cq")["status"] == "queued"
    end

    test "is cleared by the boot that finishes a Stop a crash cut short" do
      delegate("running")
      mark_stop()
      for id <- ["p", "c"], do: :ok = HalC2.Streams.flush_shell(id)

      Recovery.run()
      Recovery.continue()

      assert %{"status" => "cancelled"} = task()
      refute Map.has_key?(task(), "stopRequestedAt")
    end
  end

  # Upstream #20310: the task of a follow-up whose end never reached the caller.
  test "a Stop ends a task left running after its subagent finished, once, and wakes nobody" do
    delegate("completed", %{"followUpMessageId" => "told-1"})
    before = child_run("cr")

    assert :ok = Delegation.stop_delegated("p")
    assert :ok = Delegation.stop_delegated("p")

    HalC2.Test.Mc.World.await_stream("p", fn state ->
      task = StreamState.get(state, "subagent")["task"]

      task["completionDelivery"]["state"] == "disposed" and
        not is_map_key(task, "stopRequestedAt")
    end)

    assert %{"status" => "cancelled"} = task()
    assert child_run("cr") == before
    refute woken?()

    # The end of its run, told late, brings nothing back.
    Delegation.finished("c", "cr", "completed")
    assert %{"status" => "cancelled"} = task()
    refute woken?()
  end

  describe "a task whose child's program could not be reattached" do
    test "is interrupted when its caller's program was reattached and nothing continues the child" do
      delegate("running")
      # As `reattach/0` leaves it: the child settled, the caller going on, so neither
      # is one of the threads `run/0` found active.
      Recovery.settle("c")
      :persistent_term.put({Recovery, :failed}, [{"c", nil}])
      on_exit(fn -> :persistent_term.erase({Recovery, :failed}) end)

      Recovery.continue()

      assert %{"status" => "interrupted"} = task()
    end

    # Its program outlived the stop but not the boot, so the first pass left it out.
    test "wakes nobody for a child of its caller that had ended before the stop" do
      delegate("completed")

      {:ok, _} =
        HalC2.Streams.commit("p", :thread, [run("pr", 1, "completed", %{"completedAt" => @at})])

      survivor = %{dir: "gone", snapshot: %{runtime: __MODULE__.NoRuntime}}
      HalC2.PersistentTerm.put({Recovery, :survivors}, %{"p" => survivor})
      on_exit(fn -> :persistent_term.erase({Recovery, :survivors}) end)
      Recovery.start_reattach()
      Recovery.continue()

      assert %{"status" => "completed", "completionDelivery" => %{"state" => "disposed"}} =
               task()

      refute woken?()
    end
  end

  describe "a check that runs as a restart's continuation is sent" do
    # The check first reads the child quiet, with its run interrupted; the continuation's
    # message and run then land and its effect's row goes before the check reads the
    # child's continuations. Neither is in what it read first.
    test "does not settle the task as the interrupted run" do
      delegate("interrupted")
      message = "message:restart-continuation:cr"
      key = "effect:c:effect-continue"

      :ok =
        HalC2.Store.put_meta(
          key,
          JSON.encode!(%{
            "id" => "effect-continue",
            "threadId" => "c",
            "type" => "provider-runtime.continue",
            "status" => "running",
            "createdAt" => @at,
            "args" => %{"command" => %{"messageId" => message}}
          })
        )

      hook_with(fn
        :continuations, "c" ->
          {:ok, _} =
            HalC2.Streams.commit("c", :thread, [
              {"message", message,
               %{"s" => %{"id" => message, "runId" => "cr2", "role" => "user", "text" => "Go"}}},
              run("cr2", 2, "running")
            ])

          :ok = HalC2.Store.delete_meta(key)

        _stage, _id ->
          :ok
      end)

      assert :ok = Delegation.settle_if_quiet("c")
      assert task()["status"] == "running"
      refute woken?()
    end
  end

  describe "a task whose child thread was never created" do
    test "fails at boot but is left alone once a launch may be under way" do
      {:ok, _} =
        HalC2.Streams.commit("p", :thread, [
          thread("p"),
          {"subagent", "task",
           %{
             "s" => %{
               "id" => "task",
               "origin" => "app_owned",
               "childThreadId" => "c",
               "status" => "running",
               "completionDelivery" => %{"state" => "pending"}
             }
           }},
          {"node", "task",
           %{"s" => %{"id" => "task", "kind" => "subagent", "status" => "running"}}}
        ])

      assert Delegation.reconcile("p", false) == 0
      assert task()["status"] == "running"
      assert Delegation.reconcile("p") == 1
      assert %{"status" => "failed", "completionDelivery" => %{"state" => "disposed"}} = task()
    end
  end

  describe "a follow-up sent to a finished subagent (upstream #17696)" do
    defp finished do
      :ok =
        delegate("completed", %{
          "status" => "completed",
          "completedAt" => @at,
          "providerInstanceId" => "codex",
          "completionDelivery" => %{"state" => "delivered", "observedByRunId" => "pr"}
        })
    end

    defp follow_up(send \\ fn -> {:ok, %{}} end),
      do: Delegation.follow_up("p", "c", "um2", "more", send)

    defp subagent(id) do
      "p"
      |> HalC2.Streams.ensure()
      |> HalC2.Streams.Server.state()
      |> StreamState.get("subagent")
      |> Map.get(id)
    end

    # The child is quiet between the send and the run its message starts: that quiet
    # is the first task's end, not the follow-up's.
    test "is not settled before its message's run, and ends with that run's answer" do
      finished()
      assert {{:ok, _}, id} = follow_up()
      assert is_binary(id) and id != "task"
      assert Delegation.task_id("p", "c") == id
      # A retried send (the same message) finds the same task.
      assert {{:ok, _}, ^id} = follow_up()

      assert :ok = Delegation.settle_if_quiet("c")
      assert %{"status" => "running", "followUpMessageId" => "um2"} = subagent(id)

      {:ok, _} =
        HalC2.Streams.commit("c", :thread, [
          run("cr2", 2, "completed", %{"completedAt" => @at, "userMessageId" => "um2"}),
          {"message", "m2",
           %{"s" => %{"id" => "m2", "runId" => "cr2", "role" => "assistant", "text" => "final"}}}
        ])

      assert :ok = Delegation.settle_if_quiet("c")
      assert %{"status" => "completed", "result" => "final"} = subagent(id)
      assert %{"status" => "completed"} = task()
      assert Delegation.task_id("p", "c") == id
    end

    # The child has the message: a send made again learns what became of the first one.
    test "sent again once its message is in, names its task, or none when a turn took it" do
      finished()
      assert {{:ok, _}, id} = follow_up()

      {:ok, _} =
        HalC2.Streams.commit("c", :thread, [
          run("cr2", 2, "running", %{"userMessageId" => "um2"}),
          user_message("um2", "cr2")
        ])

      assert {{:ok, _}, ^id} = follow_up()

      {:ok, _} =
        HalC2.Streams.commit("p", :thread, [
          {"subagent", id, %{"s" => %{"status" => "completed", "completedAt" => @at}}}
        ])

      {:ok, _} = HalC2.Streams.commit("c", :thread, [user_message("um3", "cr2")])
      tasks = fn -> "p" |> HalC2.Streams.state() |> StreamState.list("subagent") |> length() end
      before = tasks.()

      assert {{:ok, _}, nil} =
               Delegation.follow_up("p", "c", "um3", "more", fn -> {:ok, %{}} end)

      assert tasks.() == before
    end

    defp user_message(id, run_id),
      do:
        {"message", id,
         %{"s" => %{"id" => id, "runId" => run_id, "role" => "user", "text" => "more"}}}

    # Found by the follow-up property: the answer before its message was the first
    # task's, which the caller already has.
    test "whose run ends without a word does not report the first task's answer" do
      finished()

      {:ok, _} =
        HalC2.Streams.commit("c", :thread, [
          {"message", "m1",
           %{"s" => %{"id" => "m1", "runId" => "cr", "role" => "assistant", "text" => "first"}}}
        ])

      assert {{:ok, _}, id} = follow_up()

      {:ok, _} =
        HalC2.Streams.commit("c", :thread, [
          run("cr2", 2, "completed", %{"completedAt" => @at, "userMessageId" => "um2"})
        ])

      assert :ok = Delegation.settle_if_quiet("c")

      assert %{
               "status" => "completed",
               "result" => "Child task completed without an assistant result."
             } =
               subagent(id)
    end

    # Upstream #33446: one sent from a shell, with no thread behind it.
    test "from outside any thread is the caller's task, with its turn over or not" do
      finished()
      {:ok, _} = HalC2.Streams.commit("p", :thread, [run("pr", 1, "completed")])
      assert {{:ok, _}, id} = Delegation.follow_up(nil, "c", "um2", "more", fn -> {:ok, %{}} end)
      assert %{"status" => "running", "runId" => "pr", "childThreadId" => "c"} = subagent(id)

      {:ok, _} = HalC2.Streams.commit("p", :thread, [run("pr2", 2, "running")])
      refused = fn -> {:error, :refused, "busy"} end
      # The first follow-up is still open: a second message is part of it.
      assert {{:error, :refused, "busy"}, nil} =
               Delegation.follow_up(nil, "c", "um3", "more", refused)

      {:ok, _} =
        HalC2.Streams.commit("p", :thread, [
          {"subagent", id, %{"s" => %{"status" => "completed"}}}
        ])

      assert {{:error, :refused, "busy"}, id} =
               Delegation.follow_up(nil, "c", "um3", "more", refused)

      assert %{"status" => "failed", "runId" => "pr2"} = subagent(id)
    end

    # A rewound turn is hidden, and one cancelled in the queue never ran: a task on either
    # would not show.
    test "from outside any thread hangs on the caller's last turn that still shows" do
      finished()

      {:ok, _} =
        HalC2.Streams.commit("p", :thread, [
          run("pr", 1, "completed", %{"startedAt" => @at}),
          run("pr2", 2, "rolled_back", %{"startedAt" => @at}),
          run("pr3", 3, "cancelled")
        ])

      assert {{:ok, _}, id} = Delegation.follow_up(nil, "c", "um2", "more", fn -> {:ok, %{}} end)
      assert %{"runId" => "pr"} = subagent(id)
    end

    test "by its caller's agent after its turn, or by another thread, is no task" do
      finished()
      {:ok, _} = HalC2.Streams.commit("p", :thread, [run("pr", 1, "completed")])
      {:ok, _} = HalC2.Streams.commit("q", :thread, [thread("q"), run("qr", 1, "running")])

      for sender <- ["p", "q"] do
        assert {{:ok, _}, nil} =
                 Delegation.follow_up(sender, "c", "um2", "more", fn -> {:ok, %{}} end)
      end
    end

    test "from outside any thread is no task of a deleted caller's, nor of a thread that is no subagent" do
      finished()
      {:ok, _} = HalC2.Streams.commit("p", :thread, [thread("p", %{"deletedAt" => @at})])

      for id <- ["c", "p"] do
        assert {{:ok, _}, nil} =
                 Delegation.follow_up(nil, id, "um2", "more", fn -> {:ok, %{}} end)
      end
    end

    defp queued_follow_up do
      finished()
      {:ok, _} = HalC2.Streams.commit("c", :thread, [run("cr2", 2, "running")])
      assert {{:ok, _}, id} = follow_up()

      {:ok, _} =
        HalC2.Streams.commit("c", :thread, [
          run("cr3", 3, "queued", %{"userMessageId" => "um2"}),
          run("cr4", 4, "queued", %{"userMessageId" => "um3"}),
          {"message", "um2",
           %{"s" => %{"id" => "um2", "runId" => "cr3", "role" => "user", "text" => "more"}}}
        ])

      id
    end

    defp child_runs do
      runs = "c" |> HalC2.Streams.state() |> StreamState.list("run")
      Map.new(runs, &{&1["id"], &1["status"]})
    end

    # Upstream #21487: the turn before it and the message behind it are the user's.
    test "behind another turn is queued, and its cancel takes only its run out" do
      id = queued_follow_up()
      assert {:ok, %{"status" => "queued"}} = Delegation.task_status("p", id)
      assert {:ok, %{"status" => "cancelled"}} = Delegation.cancel("p", id)

      assert %{"cr2" => "running", "cr3" => "cancelled", "cr4" => "queued"} = child_runs()
      assert %{"completionDelivery" => %{"state" => "disposed"}} = subagent(id)
    end

    test "is the only task that reads queued: one whose child holds only a wake is running" do
      delegate("running")
      held = run("cr", 1, "queued", %{"queueHeld" => true, "userMessageId" => "wake"})
      {:ok, _} = HalC2.Streams.commit("c", :thread, [held])
      assert {:ok, %{"status" => "running"}} = Delegation.task_status("p", "c")
    end

    test "whose queued message the user cancelled is cancelled without stopping the turn before it" do
      id = queued_follow_up()

      {:ok, _} =
        HalC2.Streams.commit("c", :thread, [
          run("cr3", 3, "cancelled", %{"userMessageId" => "um2", "completedAt" => @at})
        ])

      assert {:ok, %{"status" => "cancelled"}} = Delegation.cancel("p", id)
      assert %{"cr2" => "running", "cr4" => "queued"} = child_runs()
    end

    test "whose queued message the user cancelled ends cancelled, not as the turn before it" do
      id = queued_follow_up()

      # Held when it was cancelled: such a run is never a thread's latest.
      {:ok, _} =
        HalC2.Streams.commit("c", :thread, [
          run("cr2", 2, "completed", %{"completedAt" => @at}),
          run("cr3", 3, "cancelled", %{
            "userMessageId" => "um2",
            "queueHeld" => true,
            "completedAt" => @at
          }),
          run("cr4", 4, "cancelled", %{"queueHeld" => true, "completedAt" => @at})
        ])

      assert :ok = Delegation.settle_if_quiet("c")
      assert %{"status" => "cancelled"} = subagent(id)
    end

    test "promoted into the running turn ends with that turn and its answer" do
      id = queued_follow_up()

      {:ok, _} =
        HalC2.Streams.commit("c", :thread, [
          run("cr3", 3, "cancelled", %{"userMessageId" => "um2", "completedAt" => @at}),
          run("cr4", 4, "cancelled", %{"completedAt" => @at}),
          {"message", "um2", %{"s" => %{"runId" => "cr2"}}}
        ])

      assert {:ok, %{"status" => "running"}} = Delegation.task_status("p", id)

      {:ok, _} =
        HalC2.Streams.commit("c", :thread, [
          run("cr2", 2, "completed", %{"completedAt" => @at}),
          {"message", "m2",
           %{"s" => %{"id" => "m2", "runId" => "cr2", "role" => "assistant", "text" => "final"}}}
        ])

      assert :ok = Delegation.settle_if_quiet("c")
      assert %{"status" => "completed", "result" => "final"} = subagent(id)
    end

    test "that could not be sent fails" do
      finished()
      assert {{:error, :refused, "busy"}, id} = follow_up(fn -> {:error, :refused, "busy"} end)

      assert %{"status" => "failed", "result" => "The follow-up was not sent: busy"} =
               subagent(id)

      assert %{"completionDelivery" => %{"state" => "disposed"}} = subagent(id)
    end

    # Found by the follow-up property: the end of the interrupted run sent the child
    # its delegate's result, and it went back to work on a cancelled task.
    test "cancelled, leaves no result of what the child delegated to wake it" do
      finished()
      assert {{:ok, _}, id} = follow_up()

      {:ok, _} =
        HalC2.Streams.commit("c", :thread, [
          run("cr2", 2, "completed", %{"completedAt" => @at, "userMessageId" => "um2"}),
          run("cr3", 3, "running"),
          {"subagent", "own",
           %{
             "s" => %{
               "id" => "own",
               "origin" => "app_owned",
               "runId" => "cr2",
               "childThreadId" => "grandchild",
               "status" => "completed",
               "completionDelivery" => %{"state" => "pending", "observedByRunId" => nil}
             }
           }}
        ])

      assert {:ok, %{"status" => "cancelled"}} = Delegation.cancel("p", id)

      assert %{"completionDelivery" => %{"state" => "disposed"}} =
               "c"
               |> HalC2.Streams.ensure()
               |> HalC2.Streams.Server.state()
               |> StreamState.get("subagent")
               |> Map.get("own")
    end

    test "is not a task while the first one is still at work" do
      :ok = delegate("running", %{"providerInstanceId" => "codex"})
      assert {{:ok, _}, nil} = follow_up()
    end
  end

  describe "a task whose child passed a held run that was then cancelled" do
    # The held run is numbered above the run that passed it, but it never
    # started: the child ended with the passed run, answer and all.
    test "settles from the run that passed it, not the cancelled held run" do
      :ok = delegate("failed")

      {:ok, _} =
        HalC2.Streams.commit("c", :thread, [
          run("cr2", 2, "completed", %{"completedAt" => @at}),
          {"message", "m2",
           %{"s" => %{"id" => "m2", "runId" => "cr2", "role" => "assistant", "text" => "done"}}},
          run("cr3", 3, "cancelled", %{"completedAt" => @at, "queueHeld" => true})
        ])

      assert Delegation.reconcile("p") == 1
      assert %{"status" => "completed", "result" => "done"} = task()
    end
  end

  # hal-c2#3844: a run cancelled before it started did none of the task's work.
  describe "a task whose child had a message cancelled in its queue" do
    setup %{tmp_dir: dir} do
      home = Application.get_env(:hal_c2, :home)
      Application.put_env(:hal_c2, :home, dir)
      on_exit(fn -> Application.put_env(:hal_c2, :home, home) end)
      start_supervised!(HalC2.Settings)
      delegate("running")
      commit_c([{"run", "cr", %{"s" => %{"startedAt" => @at}}}, run("cr2", 2, "queued")])
      :ok
    end

    for status <- ~w(completed failed interrupted) do
      test "ends #{status}, as its turn did, and tells its caller once" do
        remove("cr2")
        end_child(unquote(status))
        for _ <- 1..2, do: Delegation.finished("c", "cr", unquote(status))

        assert %{
                 "status" => unquote(status),
                 "completionDelivery" => %{"state" => "delivered"}
               } = task()

        assert [_one] = messages("message:delegate-result:")
      end
    end

    test "ends as its turn did when the message is cancelled after it" do
      commit_c([{"run", "cr2", %{"s" => %{"queueHeld" => false}}}])
      end_child("completed")
      Delegation.finished("c", "cr", "completed")
      assert task()["status"] == "running"

      remove("cr2")
      Delegation.finished("c", "cr", "completed")
      assert %{"status" => "completed"} = task()
    end

    test "is interrupted, and its caller told, when a restart ends its turn" do
      remove("cr2")
      stop_and_boot()

      assert %{"status" => "interrupted", "completionDelivery" => %{"state" => "delivered"}} =
               task()

      assert [_one] = messages("message:delegate-result:")
    end

    test "is continued by the restart that ended its turn" do
      continue = {HalC2.Upgrade, :continue_threads}
      HalC2.PersistentTerm.put(continue, true)
      on_exit(fn -> :persistent_term.erase(continue) end)
      start_supervised!(HalC2.Orchestration.Effects)
      working_provider()
      native = %{"id" => "ct", "nativeThreadRef" => %{"nativeId" => "native"}}

      commit_c([
        {"run", "cr", %{"s" => %{"providerThreadId" => "ct"}}},
        {"provider-thread", "ct", %{"s" => native}}
      ])

      remove("cr2")
      stop_and_boot()
      :ok = HalC2.Orchestration.Effects.drain("c")

      assert %{"cr" => "interrupted", "cr2" => "cancelled"} = runs = child_runs()
      assert map_size(runs) == 3
      assert %{"status" => "running"} = task()
      refute woken?()
    end

    test "waits for the reset of the usage limit its turn hit" do
      settings(%{"autoResumeLimitedThreads" => true})
      agent("codex")
      remove("cr2")
      limit("cr")
      for id <- ["p", "c"], do: HalC2.Streams.flush_shell(id)
      Delegation.finished("c", "cr", "failed")

      assert {:ok, %{"status" => "running", "resumesAt" => @reset}} =
               Delegation.task_status("p", "task")

      {:ok, reset, _} = DateTime.from_iso8601(@reset)
      assert %{} = LimitRecovery.decide("c", DateTime.to_unix(reset, :millisecond))
    end

    test "ends cancelled when that was all it had" do
      commit_c([{"run", "cr", Patch.delete()}])
      remove("cr2")
      Delegation.finished("c", "cr2", "cancelled")
      assert %{"status" => "cancelled"} = task()
    end

    defp commit_c(entities), do: {:ok, _} = HalC2.Streams.commit("c", :thread, entities)

    # The user takes run `run_id` out of the child's queue.
    defp remove(run_id) do
      assert {:ok, _} =
               HalC2.Orchestration.dispatch(%{
                 "type" => "queued-run.cancel",
                 "commandId" => "remove-" <> run_id,
                 "threadId" => "c",
                 "runId" => run_id
               })
    end
  end

  describe "a task that finishes while Claude's runtimes are down" do
    # A settled Claude child's process is given back, looked up where it may not be.
    test "settles as it would with them up" do
      :ok = delegate("completed")
      :ok = stop_supervised(HalC2.Claude.Registry)

      assert :ok = Delegation.finished("c", "cr", "completed")
      assert %{"status" => "completed"} = task()
    end
  end

  describe "a finished task's Claude process" do
    # The monitor belongs to an old run, whose ended items a long child keeps out of memory.
    test "stays while a monitor of a run long over still runs in it" do
      finish_with_old_monitor("running")
      refute_received :released
    end

    test "goes once that monitor is over too" do
      finish_with_old_monitor("completed")
      assert_received :released
    end

    defp finish_with_old_monitor(status) do
      HalC2.Test.Env.put_app(:stream_hot_items, 1)
      start_supervised!(HalC2.Mcp)
      :ok = delegate("completed")

      item = fn id, run, ordinal, fields ->
        {"turn-item", id,
         %{"s" => Map.merge(%{"id" => id, "runId" => run, "ordinal" => ordinal}, fields)}}
      end

      monitor = %{
        "type" => "dynamic_tool",
        "toolName" => "Monitor",
        "title" => "Monitor",
        "status" => status
      }

      {:ok, _} =
        HalC2.Streams.commit("c", :thread, [
          item.("monitor", "cr", 1, monitor),
          run("cr2", 2, "completed", completed("completed"))
          | for(n <- 2..5, do: item.("i#{n}", "cr2", n, %{"status" => "completed"}))
        ])

      state = HalC2.Streams.Server.state(HalC2.Streams.ensure("c"))
      # Only one that still runs is kept in memory (`StreamState`).
      assert Map.has_key?(StreamState.get(state, "turn-item"), "monitor") == (status == "running")
      assert %{"status" => ^status} = StreamState.fetch(state, "turn-item", "monitor")

      runtime_stand_in("c")
      assert :ok = Delegation.finished("c", "cr2", "completed")
      assert %{"status" => "completed"} = task()
    end

    # In the registry as the child's Claude runtime; says when it is told to stop.
    defp runtime_stand_in(thread_id) do
      test = self()

      start_supervised!(
        {Task,
         fn ->
           {:ok, _} = Registry.register(HalC2.Claude.Registry, thread_id, nil)
           send(test, :registered)

           receive do
             {:"$gen_call", from, :release} ->
               send(test, :released)
               GenServer.reply(from, :ok)
           end
         end}
      )

      assert_receive :registered, HalC2.Test.Wait.ms()
    end
  end

  describe "a task whose child failed with a plain-text failure" do
    # An adapter that ends a run with a string failure leaves no error item, only the
    # failure on the run itself (`TurnWriter`): the result still says why.
    test "carries the message the run recorded" do
      :ok = delegate("failed")

      :ok =
        HalC2.Streams.transact("c", :thread, fn state ->
          {[
             HalC2.Orchestration.upsert(
               state,
               "run",
               "cr",
               &Map.put(&1, "failure", "Out of quota")
             )
           ], :ok}
        end)

      assert Delegation.reconcile("p") == 1
      assert %{"status" => "failed", "result" => "Out of quota"} = task()
    end

    # A report the child wrote before its run failed still reaches the caller, after
    # the failure (upstream #34915).
    test "keeps the child's last answer after the failure" do
      :ok = delegate("failed")

      :ok =
        HalC2.Streams.transact("c", :thread, fn state ->
          {[
             HalC2.Orchestration.upsert(
               state,
               "run",
               "cr",
               &Map.put(&1, "failure", "Out of quota")
             ),
             {"message", "m1",
              %{
                "s" => %{
                  "id" => "m1",
                  "runId" => "cr",
                  "role" => "assistant",
                  "text" => "half done"
                }
              }}
           ], :ok}
        end)

      assert Delegation.reconcile("p") == 1

      assert task()["result"] ==
               "Out of quota\n\nLast assistant message before the task failed:\nhalf done"
    end

    # The provider session's `lastError` outlives its runs: a later run that failed with
    # no failure of its own must not report the earlier run's.
    test "does not report an earlier run's error as its own" do
      :ok = delegate("failed")

      :ok =
        HalC2.Streams.transact("c", :thread, fn state ->
          {[
             HalC2.Orchestration.upsert(state, "run", "cr", fn run ->
               Map.merge(run, %{"providerThreadId" => "pt"})
             end),
             {"provider-thread", "pt", %{"s" => %{"id" => "pt", "providerSessionId" => "ps"}}},
             {"provider-session", "ps", %{"s" => %{"id" => "ps", "lastError" => "Error A"}}}
           ], :ok}
        end)

      assert Delegation.reconcile("p") == 1
      assert task()["result"] == nil
    end

    test "says no answer only when nothing recorded a failure" do
      :ok = delegate("failed")
      assert Delegation.reconcile("p") == 1
      assert task()["result"] == nil
    end
  end

  describe "a task's child that links a pull request" do
    @heard %{"state" => "open", "checksFailed" => false}

    defp link_child do
      {:ok, _} =
        HalC2.Streams.commit("c", :thread, [
          thread("c", %{
            "lineage" => %{"relationshipToParent" => "subagent", "parentThreadId" => "p"},
            "pullRequests" => [
              %{
                "host" => "github.com",
                "repository" => "acme/app",
                "number" => 7,
                "url" => "https://github.com/acme/app/pull/7",
                "source" => "agent",
                "linkedAt" => @at,
                "heard" => @heard,
                "notifyPassing" => true,
                "snapshot" => %{"headSha" => "abc123", "checksState" => "pending"}
              }
            ]
          })
        ])

      :ok
    end

    defp links(id) do
      thread = id |> HalC2.Streams.state() |> StreamState.get("thread") |> Map.get(id)
      Links.visible(Links.of(thread))
    end

    test "hands it to the caller when the boot settles the task" do
      :ok = delegate("completed")
      :ok = link_child()

      assert Delegation.reconcile("p") == 1

      assert links("c") == []

      assert [%{"number" => 7, "source" => "agent", "heard" => @heard, "notifyPassing" => true}] =
               links("p")
    end

    test "hands on a watch that ended for bringing only comments, one the agent ended not" do
      :ok = delegate("completed")
      :ok = link_child()
      [link] = links("c")
      stopped = Map.put(@heard, "onlyComments", true)
      ended = Map.merge(link, %{"notify" => ["checks"], "heard" => stopped})

      dropped =
        link |> Map.delete("notifyPassing") |> Map.merge(%{"number" => 8, "notify" => []})

      {:ok, _} =
        HalC2.Streams.commit("c", :thread, [
          thread("c", %{
            "lineage" => %{"relationshipToParent" => "subagent", "parentThreadId" => "p"},
            "pullRequests" => [ended, dropped]
          })
        ])

      assert Delegation.reconcile("p") == 1
      assert links("c") == []

      assert [
               %{
                 "number" => 7,
                 "notify" => ["checks"],
                 "notifyPassing" => true,
                 "heard" => @heard
               },
               %{"number" => 8, "notify" => []}
             ] = Enum.sort_by(links("p"), & &1["number"])
    end

    # Found by prop/hal_c2/delegation_prop_test.exs: with every run rolled back no
    # run speaks for the child, yet its links are handed over, so the result names them.
    test "names it when the boot settles a task whose runs were all rolled back" do
      :ok = delegate("completed")
      :ok = link_child()
      :ok = end_child("rolled_back")

      assert Delegation.reconcile("p") == 1

      assert %{"status" => "cancelled", "result" => result} = task()

      assert result ==
               "Pull requests handed to you to watch: acme/app#7 at abc123 (checks pending)."

      assert [%{"number" => 7}] = links("p")
    end

    test "names a GitLab merge request as GitLab writes it" do
      :ok = delegate("completed")
      :ok = link_child()
      :ok = end_child("rolled_back")

      [link] = links("c")

      {:ok, _} =
        HalC2.Streams.commit("c", :thread, [
          thread("c", %{
            "lineage" => %{"relationshipToParent" => "subagent", "parentThreadId" => "p"},
            "pullRequests" => [
              %{
                link
                | "host" => "gitlab.com",
                  "url" => "https://gitlab.com/acme/app/-/merge_requests/7"
              }
            ]
          })
        ])

      assert Delegation.reconcile("p") == 1

      assert task()["result"] ==
               "Pull requests handed to you to watch: acme/app!7 at abc123 (checks pending)."
    end

    test "keeps it when the caller is deleted" do
      :ok = delegate("completed")
      :ok = link_child()
      {:ok, _} = HalC2.Streams.commit("p", :thread, [thread("p", %{"deletedAt" => @at})])

      refute ExUnit.CaptureLog.capture_log(fn ->
               assert Delegation.hand_over_pull_requests("c") == :ok
             end) =~ "handing "

      assert [%{"number" => 7}] = links("c")
      assert links("p") == []
    end

    # PR news reaches a quiet child that still owes a restart continuation:
    # `HalC2.PullRequests.Wakes` hands its links over then, before the task can
    # settle, and the settled result must still name them.
    test "names it in the result when the handover beat the settle" do
      :ok = delegate("completed")
      :ok = link_child()
      key = "effect:c:effect-continue"

      :ok =
        HalC2.Store.put_meta(
          key,
          JSON.encode!(%{
            "id" => "effect-continue",
            "threadId" => "c",
            "type" => "provider-runtime.continue",
            "status" => "running",
            "createdAt" => @at,
            "args" => %{"command" => %{"messageId" => "message:restart-continuation:cr"}}
          })
        )

      assert Delegation.hand_over_pull_requests("c") == :ok
      assert links("c") == []
      assert [%{"number" => 7}] = links("p")

      assert :ok = Delegation.settle_if_quiet("c")
      assert task()["status"] == "running"

      :ok = HalC2.Store.delete_meta(key)
      assert :ok = Delegation.settle_if_quiet("c")

      assert %{"status" => "completed", "result" => result} = task()
      assert result =~ "Pull requests handed to you to watch: acme/app#7 at abc123"
      assert result =~ "(checks pending)"
    end

    # A settle that handed the links over and then failed before it committed:
    # the retry builds the result from what was handed over, and still names it.
    test "names it in the result when a settle failed after handing over" do
      :ok = delegate("completed")
      :ok = link_child()

      hook_with(fn
        :handed_over, "c" -> exit(:settle_failed)
        _stage, _id -> :ok
      end)

      assert catch_exit(Delegation.finished("c", "cr", "completed")) == :settle_failed
      assert task()["status"] == "running"
      assert links("c") == []
      assert [%{"number" => 7}] = links("p")

      Application.delete_env(:hal_c2, :delegation_hook)
      assert :ok = Delegation.settle_if_quiet("c")

      assert %{"status" => "completed", "result" => result} = task()
      assert result =~ "Pull requests handed to you to watch: acme/app#7 at abc123"
      assert result =~ "(checks pending)"
    end

    # A handover that read the child as quiet must not tombstone its links once a new
    # turn has started on the child (hal-c2#2109).
    test "does not unlink a child's pull requests once a new run starts before unlink (hal-c2#2109)" do
      :ok = delegate("completed")

      for number <- [2099, 2100, 2107] do
        {:ok, _} =
          HalC2.Orchestration.dispatch(%{
            "type" => "thread.pull-request.link",
            "commandId" => "cmd:link:#{number}",
            "threadId" => "c",
            "host" => "github.com",
            "repository" => "acme/app",
            "number" => number,
            "url" => "https://github.com/acme/app/pull/#{number}",
            "source" => "agent"
          })
      end

      hook_with(fn
        :hand_over_unlink, "c" ->
          {:ok, _} =
            HalC2.Streams.commit("c", :thread, [
              {"run", "cr-2",
               %{
                 "s" => %{
                   "id" => "cr-2",
                   "threadId" => "c",
                   "ordinal" => 2,
                   "status" => "running",
                   "createdAt" => @at,
                   "updatedAt" => @at
                 }
               }}
            ])

        _stage, _id ->
          :ok
      end)

      assert Delegation.hand_over_pull_requests("c") == :ok
      assert Enum.map(links("c"), & &1["number"]) == [2099, 2100, 2107]
      assert links("p") == []
      assert raw_links("p") == []

      me = %{row: %{"id" => "c", "projectId" => "proj"}}

      assert {:ok, %{"number" => 2107, "alreadyLinked" => true}} =
               HalC2.Mcp.Tools.PullRequests.run(
                 "link_pull_request",
                 %{"url" => "https://github.com/acme/app/pull/2107"},
                 me
               )

      assert {:ok, %{"pullRequests" => listed}} =
               HalC2.Mcp.Tools.PullRequests.run("list_thread_pull_requests", %{}, me)

      assert Enum.map(listed, & &1["number"]) == [2099, 2100, 2107]
    end

    test "rolls back a newly added parent link without tombstoning it when the child wakes (hal-c2#2194)" do
      :ok = delegate("completed")

      {:ok, _} =
        HalC2.Orchestration.dispatch(%{
          "type" => "thread.pull-request.link",
          "commandId" => "cmd:link:created",
          "threadId" => "c",
          "host" => "github.com",
          "repository" => "acme/app",
          "number" => 2099,
          "url" => "https://github.com/acme/app/pull/2099",
          "source" => "created",
          "stack" => %{"layers" => [%{"number" => 2099}]}
        })

      {:ok, _} =
        HalC2.Orchestration.dispatch(%{
          "type" => "thread.pull-request.link",
          "commandId" => "cmd:link:agent",
          "threadId" => "c",
          "host" => "github.com",
          "repository" => "acme/app",
          "number" => 2100,
          "url" => "https://github.com/acme/app/pull/2100",
          "source" => "agent"
        })

      hook_with(fn
        :hand_over_unlink, "c" -> start_child_run("cr-2")
        _stage, _id -> :ok
      end)

      assert Delegation.hand_over_pull_requests("c") == :ok
      assert Enum.map(links("c"), & &1["number"]) == [2099, 2100]
      assert links("p") == []
      assert raw_links("p") == []

      # Once the child finishes its new turn, a later handover still links onto the parent.
      Application.delete_env(:hal_c2, :delegation_hook)

      {:ok, _} =
        HalC2.Streams.commit("c", :thread, [
          run("cr-2", 2, "completed", %{"completedAt" => @at})
        ])

      assert Delegation.hand_over_pull_requests("c") == :ok
      assert links("c") == []
      assert Enum.map(links("p"), & &1["number"]) == [2099, 2100]
    end

    test "does not remove a link the caller already held when the child wakes before unlink (hal-c2#2194)" do
      :ok = delegate("completed")

      {:ok, _} =
        HalC2.Orchestration.dispatch(%{
          "type" => "thread.pull-request.link",
          "commandId" => "cmd:parent:2099",
          "threadId" => "p",
          "host" => "github.com",
          "repository" => "acme/app",
          "number" => 2099,
          "url" => "https://github.com/acme/app/pull/2099",
          "source" => "manual"
        })

      for number <- [2099, 2100] do
        {:ok, _} =
          HalC2.Orchestration.dispatch(%{
            "type" => "thread.pull-request.link",
            "commandId" => "cmd:child:#{number}",
            "threadId" => "c",
            "host" => "github.com",
            "repository" => "acme/app",
            "number" => number,
            "url" => "https://github.com/acme/app/pull/#{number}",
            "source" => "agent"
          })
      end

      hook_with(fn
        :hand_over_unlink, "c" -> start_child_run("cr-2")
        _stage, _id -> :ok
      end)

      assert Delegation.hand_over_pull_requests("c") == :ok
      assert Enum.map(links("c"), & &1["number"]) == [2099, 2100]
      assert Enum.map(links("p"), & &1["number"]) == [2099]
    end

    test "preserves a caller tombstone when the child wakes before unlink (hal-c2#2194)" do
      :ok = delegate("completed")

      {:ok, _} =
        HalC2.Streams.commit("p", :thread, [
          thread("p", %{
            "runtimeMode" => "full-access",
            "interactionMode" => "default",
            "pullRequests" => [
              %{
                "host" => "github.com",
                "repository" => "acme/app",
                "number" => 2099,
                "url" => "https://github.com/acme/app/pull/2099",
                "source" => "stack-dismissed",
                "linkedAt" => @at
              }
            ]
          })
        ])

      {:ok, _} =
        HalC2.Orchestration.dispatch(%{
          "type" => "thread.pull-request.link",
          "commandId" => "cmd:child:2099",
          "threadId" => "c",
          "host" => "github.com",
          "repository" => "acme/app",
          "number" => 2099,
          "url" => "https://github.com/acme/app/pull/2099",
          "source" => "agent"
        })

      hook_with(fn
        :hand_over_unlink, "c" -> start_child_run("cr-2")
        _stage, _id -> :ok
      end)

      assert Delegation.hand_over_pull_requests("c") == :ok
      assert Enum.map(links("c"), & &1["number"]) == [2099]
      assert [%{"number" => 2099, "source" => "stack-dismissed"}] = raw_links("p")
    end

    test "keeps the parent link when another handover tombstoned the child before it woke (hal-c2#2194)" do
      :ok = delegate("completed")

      {:ok, _} =
        HalC2.Orchestration.dispatch(%{
          "type" => "thread.pull-request.link",
          "commandId" => "cmd:child:2099",
          "threadId" => "c",
          "host" => "github.com",
          "repository" => "acme/app",
          "number" => 2099,
          "url" => "https://github.com/acme/app/pull/2099",
          "source" => "agent"
        })

      hook_with(fn
        :hand_over_unlink, "c" ->
          {:ok, _} =
            HalC2.Orchestration.dispatch(%{
              "type" => "thread.pull-request.unlink",
              "commandId" => "cmd:other-handover",
              "threadId" => "c",
              "host" => "github.com",
              "repository" => "acme/app",
              "number" => 2099,
              "tombstone" => true,
              "onlyWhenQuiet" => true
            })

          start_child_run("cr-2")

        _stage, _id ->
          :ok
      end)

      assert Delegation.hand_over_pull_requests("c") == :ok
      assert links("c") == []
      assert Enum.map(links("p"), & &1["number"]) == [2099]
    end

    # A tombstone the caller does not carry is a link the child dismissed, not
    # one it handed back: the result does not name it.
    test "does not name a dismissed link the caller does not carry" do
      :ok = delegate("completed")

      {:ok, _} =
        HalC2.Streams.commit("c", :thread, [
          thread("c", %{
            "lineage" => %{"relationshipToParent" => "subagent", "parentThreadId" => "p"},
            "pullRequests" => [
              %{
                "host" => "github.com",
                "repository" => "acme/app",
                "number" => 7,
                "url" => "https://github.com/acme/app/pull/7",
                "source" => "stack-dismissed",
                "linkedAt" => @at
              }
            ]
          })
        ])

      assert :ok = Delegation.settle_if_quiet("c")
      assert %{"status" => "completed", "result" => result} = task()
      refute result =~ "acme/app#7"
    end
  end

  describe "a pull request the caller dismissed" do
    # The caller carries only a tombstone for it: it is not on the caller's visible
    # links, so the result does not name it, though the child still links it.
    test "is not named in the result" do
      :ok = delegate("completed")
      :ok = link_child()

      {:ok, _} =
        HalC2.Streams.commit("p", :thread, [
          thread("p", %{
            "pullRequests" => [
              %{
                "host" => "github.com",
                "repository" => "acme/app",
                "number" => 7,
                "url" => "https://github.com/acme/app/pull/7",
                "source" => "stack-dismissed",
                "linkedAt" => @at
              }
            ]
          })
        ])

      assert :ok = Delegation.settle_if_quiet("c")
      assert %{"status" => "completed", "result" => result} = task()
      refute result =~ "acme/app#7"
    end
  end

  describe "a task whose child fails or is cancelled while its worktree is prepared" do
    # Nothing but `fail_prepared/4` ends such a child's run, so it must tell the caller.
    for {status, failure, text} <- [
          {"failed", %{"message" => "no space left"},
           "Workspace preparation failed: no space left"},
          {"cancelled", nil, "Workspace preparation was cancelled."}
        ] do
      test "the caller's task settles #{status} with why" do
        delegate("preparing")
        :ok = HalC2.Streams.watch("p", self())

        assert :ok =
                 HalC2.Orchestration.fail_prepared(
                   "c",
                   "cr",
                   unquote(status),
                   unquote(Macro.escape(failure))
                 )

        await_settled()
        assert %{"status" => unquote(status), "result" => unquote(text)} = task()
        assert item()["status"] == unquote(status)
      end
    end

    defp await_settled do
      if task()["status"] == "running" do
        assert_receive {:hal_c2_stream, "p", _}, 5_000
        await_settled()
      end
    end
  end

  describe "a task whose child's workspace is being prepared (hal-c2#708)" do
    test "reads as preparing, with the stage it is at" do
      delegate("preparing")

      assert {:ok, %{"workState" => "preparing", "preparation" => preparation}} =
               Delegation.task_status("p", "task")

      assert %{"stage" => "Preparing workspace", "since" => @at} = preparation

      :ok = HalC2.Orchestration.progress_prepared("c", "cr", "setup")

      assert {:ok, %{"preparation" => %{"stage" => "Starting setup script", "since" => since}}} =
               Delegation.task_status("p", "task")

      assert since > @at
    end

    test "reads as working once its turn has started" do
      delegate("running")

      assert {:ok, %{"workState" => "working"} = status} = Delegation.task_status("p", "task")
      refute Map.has_key?(status, "preparation")
    end
  end

  describe "a task whose child's provider has yet to start its turn (upstream #24475)" do
    test "reads as starting, and as running once the provider starts it" do
      delegate("starting")

      assert {:ok, %{"status" => "starting", "workState" => "working", "next" => _}} =
               Delegation.task_status("p", "task")

      {:ok, _} = HalC2.Streams.commit("c", :thread, [run("cr", 1, "running")])
      assert {:ok, %{"status" => "running"}} = Delegation.task_status("p", "task")
    end

    test "reads as running while its workspace is prepared" do
      delegate("preparing")
      assert {:ok, %{"status" => "running"}} = Delegation.task_status("p", "task")
    end

    test "reads as how it ended, whatever its run says" do
      delegate("starting", %{"status" => "cancelled"})
      assert {:ok, %{"status" => "cancelled"}} = Delegation.task_status("p", "task")
    end
  end

  # One rule with upstream #15622: the asked wait, 4 minutes when none is asked, never
  # past the caller's MCP client limit.
  describe "a wait's length (upstream #35032)" do
    test "is 4 minutes when none is asked" do
      assert Delegation.wait_budget(nil) == 240_000
      assert Delegation.wait_budget("soon") == 240_000
    end

    test "is what was asked, between 1 ms and an hour" do
      assert Delegation.wait_budget(30 * 60_000) == 30 * 60_000
      assert Delegation.wait_budget(0) == 1
      assert Delegation.wait_budget(99_000_000) == 3_600_000
    end

    # An instance this MC does not run takes the ACP providers' limit, under the 60 s
    # their MCP client waits on a tool call.
    test "never outlasts the caller's MCP client" do
      assert Delegation.delegate_wait_limit(nil, "acp") == HalC2.Mcp.max_wait_ms("acp")
      assert Delegation.delegate_wait_limit(nil, "acp") < 60_000
      assert Delegation.delegate_wait_limit(1_000, "acp") == 1_000
    end

    test "leaves thread_wait's default at 10 minutes" do
      assert HalC2.Mcp.Tools.wait_timeout(nil) == 600_000
    end
  end

  describe "a task that ends failed (hal-c2#896)" do
    # The child's provider session, as a runtime that has answered leaves it.
    defp with_session do
      {:ok, _} =
        HalC2.Streams.commit("c", :thread, [
          {"provider-session", "ps",
           %{"s" => %{"id" => "ps", "threadId" => "c", "status" => "ready"}}}
        ])

      :ok
    end

    defp session do
      "c"
      |> HalC2.Streams.ensure()
      |> HalC2.Streams.Server.state()
      |> StreamState.get("provider-session")
      |> Map.get("ps")
    end

    test "stops its child's provider, so nothing works on after the caller hears it failed" do
      delegate("running")
      with_session()
      end_child("failed")

      assert :ok = Delegation.finished("c", "cr", "failed")
      assert %{"status" => "failed"} = task()
      assert %{"status" => "stopped"} = session()
    end

    test "a task that completed leaves its child's session for the user to continue" do
      delegate("running")
      with_session()
      end_child("completed")

      assert :ok = Delegation.finished("c", "cr", "completed")
      assert %{"status" => "completed"} = task()
      assert %{"status" => "ready"} = session()
    end
  end

  describe "a request the provider instance refuses" do
    test "ends the task failed instead of leaving it running" do
      delegate("running")

      assert {:error, _} =
               Delegation.request(%{
                 "parentThreadId" => "p",
                 "parentRunId" => "pr",
                 "task" => "x",
                 "modelSelection" => %{"instanceId" => "ghost", "model" => "m"}
               })

      failed =
        "p"
        |> HalC2.Streams.ensure()
        |> HalC2.Streams.Server.state()
        |> StreamState.list("subagent")
        |> Enum.find(&(&1["id"] != "task"))

      assert %{"status" => "failed", "completionDelivery" => %{"state" => "disposed"}} = failed
    end
  end

  # Muse Code offers approval-required and full access only.
  describe "a request on a provider that lacks the access mode" do
    setup %{tmp_dir: dir} do
      HalC2.Test.Env.put_app(:home, dir)
      start_supervised!(HalC2.Settings)
      {:ok, _} = HalC2.Settings.update(&Map.put(&1, "providers", %{"muse" => muse(dir)}))
      delegate("running")
      :ok
    end

    test "steps down to the broadest it offers that is no broader than the caller's" do
      parent_mode("auto-accept-edits")
      Delegation.request(on_muse(%{}))
      assert [%{"childThreadId" => child}] = others()
      assert HalC2.Mcp.Tools.thread(child)["runtimeMode"] == "approval-required"
    end

    test "is refused, leaving no task, when it asks for that mode" do
      assert {:error, message} = Delegation.request(on_muse(%{"runtimeMode" => "auto"}))
      assert message =~ "approval-required, full-access"
      assert others() == []
    end

    # Never run: the child's turn is not what is tested, and fails on it.
    defp muse(dir) do
      binary = Path.join(dir, "muse")
      File.write!(binary, "#!/bin/sh\nexit 1\n")
      File.chmod!(binary, 0o755)
      %{"enabled" => true, "binaryPath" => binary}
    end

    defp on_muse(extra) do
      Map.merge(
        %{
          "parentThreadId" => "p",
          "parentRunId" => "pr",
          "task" => "x",
          "modelSelection" => %{"instanceId" => "muse", "model" => "fake/one"}
        },
        extra
      )
    end

    defp parent_mode(mode) do
      {:ok, _} =
        HalC2.Streams.commit("p", :thread, [{"thread", "p", %{"s" => %{"runtimeMode" => mode}}}])
    end

    defp others do
      "p"
      |> HalC2.Streams.state()
      |> StreamState.list("subagent")
      |> Enum.reject(&(&1["id"] == "task"))
    end
  end

  describe "a wait that times out as the child ends" do
    test "answers with the end and does not leave the caller to be woken" do
      delegate("running", %{"completionWake" => "settled_only"})

      hook_with(fn
        :expiring, _ ->
          end_child("completed")
          Delegation.finished("c", "cr", "completed")

        _, _ ->
          :ok
      end)

      assert {:ok, %{"status" => "completed"} = answer} = Delegation.wait("p", "task", 1)
      refute answer["waitTimedOut"]
      assert task()["completionDelivery"]["state"] == "acknowledged"
      refute woken?()
    end
  end

  # The session that ran a command of the child's first run is gone, its last run ended.
  describe "a command of an earlier run cut off with its session (hal-c2#3831)" do
    test "leaves the task completed when the last run went on without it" do
      assert cut_off_at("2026-09-23T10:01:00.000Z") == "completed"
    end

    test "interrupts the task when it still ran as the last run ended" do
      assert cut_off_at("2026-09-23T10:09:00.000Z") == "interrupted"
    end

    defp cut_off_at(at) do
      delegate("completed")

      command = %{
        "id" => "build",
        "type" => "command_execution",
        "runId" => "cr",
        "input" => "make",
        "background" => true,
        "status" => "interrupted",
        "startedAt" => @at,
        "completedAt" => at
      }

      {:ok, _} =
        HalC2.Streams.commit("c", :thread, [
          run("cr2", 2, "completed", %{"completedAt" => "2026-09-23T10:05:00.000Z"}),
          {"turn-item", "build", %{"s" => HalC2.Orchestration.Recovery.cut_off(command)}}
        ])

      assert :ok = Delegation.finished("c", "cr2", "completed")
      assert woken?()
      task()["status"]
    end

    test "wakes no thread let go with a result of its own still to come" do
      delegate("completed")

      own = %{
        "id" => "own",
        "threadId" => "c",
        "runId" => "cr",
        "origin" => "app_owned",
        "status" => "completed",
        "result" => "found it",
        "completionDelivery" => %{"state" => "pending", "observedByRunId" => nil}
      }

      server = %{
        "id" => "server",
        "type" => "command_execution",
        "runId" => "cr",
        "input" => "mise run mc",
        "ordinal" => 1,
        "background" => true,
        "status" => "running",
        "startedAt" => @at
      }

      {:ok, _} =
        HalC2.Streams.commit("c", :thread, [
          {"subagent", "own", %{"s" => own}},
          {"turn-item", "server", %{"s" => server}}
        ])

      HalC2.Streams.flush_shell("c")
      assert :ok = HalC2.Orchestration.release_session("c", "Thread settled.")
      # What the release reports, it has started by now.
      for pid <- Task.Supervisor.children(HalC2.Streams.Tasks) do
        ref = Process.monitor(pid)
        assert_receive {:DOWN, ^ref, _, _, _}, 5_000
      end

      child = HalC2.Streams.state("c")
      assert StreamState.get(child, "turn-item")["server"]["status"] == "interrupted"
      assert Map.keys(StreamState.get(child, "run")) == ["cr"]
      assert StreamState.get(child, "subagent")["own"]["completionDelivery"]["state"] == "pending"
    end
  end

  # A wait no longer holds its caller's turn once the user writes into it or it ends.
  describe "a waited-for task whose caller moved on (Upstream #27387, #32573)" do
    defp steer_caller do
      {:ok, _} =
        HalC2.Streams.commit("p", :thread, [
          {"message", "steer",
           %{
             "s" => %{
               "id" => "steer",
               "role" => "user",
               "runId" => "pr",
               "createdBy" => "user",
               "text" => "keep going"
             }
           }}
        ])

      :ok
    end

    test "that ends after a steer wakes the caller with its result" do
      delegate("running", %{"completionWake" => "settled_only"})
      steer_caller()
      end_child("completed")

      assert :ok = Delegation.finished("c", "cr", "completed")
      assert task()["completionDelivery"]["state"] == "delivered"
      assert woken?()
    end

    test "answers its wait when the caller is steered, and wakes the caller once it ends" do
      delegate("running", %{"completionWake" => "settled_only"})
      waiter = Task.async(fn -> Delegation.wait("p", "task", 600_000) end)
      steer_caller()

      assert {:ok, %{"status" => "running", "waitEnded" => true}} = Task.await(waiter)
      assert task()["completionWake"] == "always"
    end

    test "answers its wait when the caller's run ends" do
      delegate("running", %{"completionWake" => "settled_only"})
      waiter = Task.async(fn -> Delegation.wait("p", "task", 600_000) end)
      {:ok, _} = HalC2.Streams.commit("p", :thread, [run("pr", 1, "completed")])

      assert {:ok, %{"status" => "running", "waitEnded" => true}} = Task.await(waiter)
      end_child("completed")
      assert :ok = Delegation.finished("c", "cr", "completed")
      assert task()["completionDelivery"]["state"] == "delivered"
      assert woken?()
    end

    # The child ends as the wait gives the task up: its end wakes the caller, so the
    # wait's answer must not hand the result over a second time.
    test "that ends as its wait gives it up after a steer is handed over once" do
      delegate("running", %{"completionWake" => "settled_only"})
      end_as_given_up()
      waiter = Task.async(fn -> Delegation.wait("p", "task", 600_000) end)
      steer_caller()

      assert {:ok, %{"status" => "completed", "waitEnded" => true} = reply} = Task.await(waiter)
      assert reply["summary"] == nil
      assert task()["completionDelivery"]["state"] == "delivered"
      assert woken?()
    end

    # The end was promised to the wait, and the steer that has the provider cancel the
    # tool call lands before the reply (hal-c2#3174).
    test "that is steered after its end was promised to the wait wakes the caller" do
      delegate("running", %{"completionWake" => "settled_only"})
      end_child("completed")
      assert :ok = Delegation.finished("c", "cr", "completed")
      assert task()["completionDelivery"]["state"] == "acknowledged"
      refute woken?()
      steer_caller()

      assert {:ok, %{"status" => "completed"} = reply} = Delegation.wait("p", "task", 600_000)
      assert reply["summary"] == nil
      assert task()["completionDelivery"]["state"] == "delivered"
      assert woken?()
    end

    # A result the caller read is told, though no turn of its own was running to read it.
    test "that ended and was read already is not handed over again by a later wait" do
      delegate("running", %{"completionWake" => "settled_only"})
      {:ok, _} = HalC2.Streams.commit("p", :thread, [run("pr", 1, "completed")])
      end_child("completed")
      assert :ok = Delegation.finished("c", "cr", "completed")

      assert {:ok, %{"status" => "completed"}} =
               Delegation.task_status("p", "task", acknowledge: true)

      read = task()["completionDelivery"]
      assert read["state"] == "acknowledged"

      assert {:ok, %{"status" => "completed"} = reply} = Delegation.wait("p", "task", 600_000)
      refute reply["waitEnded"]
      assert task()["completionDelivery"] == read
    end

    test "that ends as its wait times out is handed over once" do
      delegate("running", %{"completionWake" => "settled_only"})
      end_as_given_up()

      assert {:ok, %{"status" => "completed"} = reply} = Delegation.wait("p", "task", 0)
      assert reply["summary"] == nil
      assert task()["completionDelivery"]["state"] == "delivered"
      assert woken?()
    end

    defp end_as_given_up do
      hook_with(fn
        :expired, "task" ->
          {:ok, _} =
            HalC2.Streams.commit("c", :thread, [
              {"message", "answer",
               %{
                 "s" => %{
                   "id" => "answer",
                   "runId" => "cr",
                   "role" => "assistant",
                   "text" => "done"
                 }
               }}
            ])

          end_child("completed")
          :ok = Delegation.finished("c", "cr", "completed")

        _stage, _id ->
          :ok
      end)
    end
  end

  describe "a queued notice of a child's question (Upstream #25680)" do
    # The caller's queue holds a notice of the child's request `req` in `status`, one
    # the child's turn stops on, or with `capability` "message" one it works on past.
    defp queue_notice(status, capability \\ "live") do
      delegate("running")

      {:ok, _} =
        HalC2.Streams.commit("c", :thread, [
          {"runtime-request", "req",
           %{
             "s" => %{
               "id" => "req",
               "kind" => "user_input",
               "status" => status,
               "responseCapability" => %{"type" => capability}
             }
           }}
        ])

      {:ok, _} =
        HalC2.Streams.commit("p", :thread, [
          run("notice", 2, "queued", %{"userMessageId" => "notice", "queuePosition" => 1}),
          {"message", "notice",
           %{
             "s" => %{
               "id" => "notice",
               "role" => "user",
               "runId" => "notice",
               "createdBy" => "system",
               "text" => "the child asks",
               "notification" => %{
                 "source" => %{"kind" => "delegated_task", "taskIds" => ["task"]},
                 "workerThreadId" => "c",
                 "requestId" => "req"
               }
             }
           }}
        ])

      :ok
    end

    defp notice_status do
      "p"
      |> HalC2.Streams.ensure()
      |> HalC2.Streams.Server.state()
      |> StreamState.get("run")
      |> get_in(["notice", "status"])
    end

    for status <- ["resolved", "cancelled"] do
      test "is dropped when the caller's queue moves on after the request was #{status}" do
        queue_notice(unquote(status))
        HalC2.Orchestration.start_next("p")
        assert notice_status() == "cancelled"
      end
    end

    # The caller's turn ended, and its queue has yet to move on.
    test "is dropped when a finished task's wake is sent first" do
      queue_notice("resolved")

      {:ok, _} =
        HalC2.Streams.commit("p", :thread, [
          {"run", "pr", %{"s" => %{"status" => "completed", "completedAt" => @at}}},
          {"subagent", "task",
           %{
             "s" => %{
               "status" => "completed",
               "completionDelivery" => %{"state" => "pending", "observedByRunId" => nil}
             }
           }}
        ])

      Delegation.flush_pending("p")
      assert notice_status() == "cancelled"
    end

    test "stays while the request still waits on an answer" do
      queue_notice("pending")
      HalC2.Orchestration.start_next("p")
      assert notice_status() == "queued"
    end

    # Takes each turn the MC starts and never drives it, so the queue stays behind it.
    defmodule HeldTurns do
      use GenServer

      def start_link(_),
        do: GenServer.start_link(__MODULE__, nil, name: HalC2.Orchestration.Effects)

      @impl true
      def init(nil), do: {:ok, nil}

      # No rewind is left to finish (`Rollback.finish_left/1`).
      @impl true
      def handle_call({:unfinished, _thread_id}, _from, state), do: {:reply, [], state}
      def handle_call(_request, _from, state), do: {:reply, :ok, state}
    end

    defp end_caller_turn do
      start_supervised!(HeldTurns)

      {:ok, _} =
        HalC2.Streams.commit("p", :thread, [
          {"run", "pr", %{"s" => %{"status" => "completed", "completedAt" => @at}}}
        ])

      :ok
    end

    defp send_to_caller(id) do
      {:ok, _} =
        HalC2.Orchestration.dispatch(%{
          "type" => "message.dispatch",
          "commandId" => "command:" <> id,
          "threadId" => "p",
          "messageId" => id,
          "text" => id,
          "attachments" => [],
          "dispatchMode" => %{"type" => "queue_after_active"},
          "createdBy" => "user",
          "creationSource" => "web"
        })

      :ok
    end

    # The run of message `id`.
    defp run_of(id) do
      "p"
      |> HalC2.Streams.state()
      |> StreamState.list("run")
      |> Enum.find(&(&1["userMessageId"] == id))
    end

    for status <- ["resolved", "cancelled"] do
      test "is dropped when the question, answered with a message, was #{status} (#3175)" do
        queue_notice(unquote(status), "message")
        HalC2.Orchestration.start_next("p")
        assert notice_status() == "cancelled"
      end
    end

    # A question answered with a message outlives the child's turn, for the user.
    test "is dropped when its child finished with the question open (#3175)" do
      queue_notice("pending", "message")
      end_child("completed")
      :ok = Delegation.finished("c", "cr", "completed")
      end_caller_turn()
      HalC2.Orchestration.start_next("p")
      assert notice_status() == "cancelled"
      assert run_of("message:delegate-result:task")["status"] == "starting"
    end

    # Its end and its wake are one transaction, so the wake must not start the notice.
    test "is dropped when the end of its child starts the queue (#3175)" do
      queue_notice("pending", "message")
      end_caller_turn()
      end_child("completed")
      :ok = Delegation.finished("c", "cr", "completed")
      assert notice_status() == "cancelled"
      assert run_of("message:delegate-result:task")["status"] == "starting"
    end

    test "starts while its child works on and the question, answered with a message, is open" do
      queue_notice("pending", "message")
      end_caller_turn()
      HalC2.Orchestration.start_next("p")
      assert notice_status() == "starting"
    end

    # The send lands after the run ended and before the queue moved on (`start_next/1`).
    test "is dropped by a send as the caller's turn ends, and what waited behind it starts (#3720)" do
      queue_notice("resolved")
      send_to_caller("first")
      end_caller_turn()
      send_to_caller("second")

      assert notice_status() == "cancelled"
      assert run_of("first")["status"] == "starting"
      assert %{"status" => "queued", "queuePosition" => 1} = run_of("second")
      assert HalC2.Streams.get("p", "run", "notice")["queuePosition"] == nil
    end

    test "is started by a send as the caller's turn ends while its question is open" do
      queue_notice("pending")
      end_caller_turn()
      send_to_caller("second")
      assert notice_status() == "starting"
      assert %{"status" => "queued", "queuePosition" => 1} = run_of("second")
    end

    test "is dropped when the user resumes the queue it is held in (#3720)" do
      queue_notice("resolved")
      send_to_caller("first")

      {:ok, _} =
        HalC2.Streams.commit(
          "p",
          :thread,
          for(
            id <- ["notice", run_of("first")["id"]],
            do: {"run", id, %{"s" => %{"queueHeld" => true}}}
          )
        )

      end_caller_turn()
      {:ok, _} = HalC2.Orchestration.dispatch(%{"type" => "queue.resume", "threadId" => "p"})
      assert notice_status() == "cancelled"
      assert run_of("first")["status"] == "starting"
    end

    # A child's stream that is slow to answer holds the caller's no longer than its limit,
    # and a question that may still be open is not dropped.
    test "starts when its child does not say in time whether the question is open" do
      queue_notice("resolved")
      end_caller_turn()
      HalC2.Test.Env.put_app(:delegation_origin_timeout, 50)
      child = HalC2.Streams.ensure("c")
      :sys.suspend(child)

      try do
        HalC2.Orchestration.start_next("p")
        assert notice_status() == "starting"
      after
        :sys.resume(child)
      end
    end

    # A read of a stream asks for its server (`HalC2.Streams.with_server/3`).
    def note_read(test, :ensured, id), do: send(test, {:read, id})
    def note_read(_test, _stage, _id), do: :ok

    test "is not looked at by a send that starts no queue (#3720)" do
      queue_notice("resolved")
      Application.put_env(:hal_c2, :streams_hook, {__MODULE__, :note_read, [self()]})
      on_exit(fn -> Application.delete_env(:hal_c2, :streams_hook) end)

      send_to_caller("behind")
      assert_received {:read, "p"}
      refute_received {:read, "c"}
      assert run_of("behind")["status"] == "queued"
    end
  end

  # Whether the child was asked to stop its run `run_id`.
  defp interrupt_requested?(run_id) do
    items = StreamState.get(HalC2.Streams.state("c"), "turn-item")
    is_map(items["turn-item:run:#{run_id}:signal:interrupt-request"])
  end

  describe "a cancel as the interrupted child reports" do
    # hal-c2#4022: the task's run ends by itself as the cancel is about to stop it, and the
    # user, or a later task, has the child at work again.
    test "stops only the task's own run, not one that started since" do
      delegate("running")

      hook_with(fn
        :cancelling, _ ->
          end_child("completed")
          Delegation.finished("c", "cr", "completed")
          commit_c([run("cr2", 2, "running", %{"startedAt" => @at})])

        _, _ ->
          :ok
      end)

      assert {:ok, %{"status" => "cancelled"} = status} = Delegation.cancel("p", "task")
      refute Map.has_key?(status, "interruptFailed")
      refute interrupt_requested?("cr2")
      assert %{"cr" => "completed", "cr2" => "running"} = child_runs()
      refute woken?()
    end

    # Has `act` happen as a cancel ends the task it marked.
    defp as_it_ends(act),
      do: meanwhile("p", fn -> is_binary(task()["stopRequestedAt"]) and act.() != nil end)

    # Wherever the later run starts on the cancel's way to the child once the task has ended.
    for step <- 1..12 do
      test "leaves a run that starts as the stop goes out, at step #{step}" do
        start_supervised!(HalC2.Orchestration.TurnWatch)
        delegate("running")

        hook_with(fn
          :cancelling, _ -> Process.put(:steps, 0)
          _, _ -> :ok
        end)

        meanwhile("c", fn ->
          at = Process.get(:steps)
          if at, do: Process.put(:steps, at + 1)

          if at == unquote(step) - 1 do
            Process.put(:on_the_way, true)
            end_child("completed")
            Delegation.finished("c", "cr", "completed")
            commit_c([run("cr2", 2, "running", %{"startedAt" => @at})])
          end
        end)

        assert {:ok, %{"status" => "cancelled"} = status} = Delegation.cancel("p", "task")
        refute Map.has_key?(status, "interruptFailed")
        # The last steps come after the stop, which ended the task's run.
        unless Process.get(:on_the_way), do: assert(interrupt_requested?("cr"))
        refute interrupt_requested?("cr2")
        assert child_runs()["cr2"] in [nil, "running"]
        assert %{"status" => "cancelled"} = task()
        refute woken?()
      end
    end

    test "records no stop in a run that has ended" do
      delegate("completed")
      assert {:ok, %{"status" => "cancelled"}} = Delegation.cancel("p", "task")
      refute interrupt_requested?("cr")
    end

    test "stops a run of the task that starts from the queue as the cancel comes" do
      start_supervised!(HalC2.Orchestration.TurnWatch)
      delegate("queued")

      as_it_ends(fn -> commit_c([run("cr", 1, "running", %{"startedAt" => @at})]) end)

      assert {:ok, %{"status" => "cancelled"}} = Delegation.cancel("p", "task")
      assert interrupt_requested?("cr")
      assert child_runs() == %{"cr" => "interrupted"}
    end

    test "cancels the wake a run of the task was still due, not a message sent since" do
      delegate("running")
      wake = %{"id" => "wm", "delegatedCompletion" => %{"parentRunId" => "cr"}}

      as_it_ends(fn ->
        commit_c([
          {"message", "wm", %{"s" => wake}},
          run("wake", 2, "queued", %{"userMessageId" => "wm"}),
          {"message", "um", %{"s" => %{"id" => "um", "createdBy" => "user"}}},
          run("user", 3, "queued", %{"userMessageId" => "um"})
        ])
      end)

      assert {:ok, %{"status" => "cancelled"}} = Delegation.cancel("p", "task")
      assert %{"wake" => "cancelled", "user" => "queued"} = child_runs()
    end

    # A run started since that ended leaves the child idle, and the cancel interrupts it.
    for status <- ~w(running completed) do
      test "stops what the task's run delegated, not what a run started since did (#{status})" do
        delegate("running")
        lineage = %{"relationshipToParent" => "subagent", "parentThreadId" => "c"}

        theirs = fn id, run_id ->
          {:ok, _} =
            HalC2.Streams.commit(id <> "-child", :thread, [
              thread(id <> "-child", %{"lineage" => lineage}),
              run(id <> "-run", 1, "running")
            ])

          task = %{
            "origin" => "app_owned",
            "childThreadId" => id <> "-child",
            "runId" => run_id,
            "completionDelivery" => %{"state" => "pending"}
          }

          for {kind, id, extra} <- [
                {"subagent", id, task},
                {"node", id, %{}},
                {"turn-item", "turn-item:subagent:" <> id,
                 %{"ordinal" => 1, "type" => "subagent"}}
              ],
              do: {kind, id, %{"s" => Map.merge(%{"id" => id, "status" => "running"}, extra)}}
        end

        hook_with(fn
          :cancelling, "task" ->
            end_child("completed")

            commit_c(
              [run("cr2", 2, unquote(status), %{"startedAt" => @at})] ++
                theirs.("old", "cr") ++ theirs.("new", "cr2")
            )

          _, _ ->
            :ok
        end)

        assert {:ok, %{"status" => "cancelled"}} = Delegation.cancel("p", "task")

        HalC2.Test.Mc.World.await_stream(
          "c",
          &(StreamState.get(&1, "subagent")["old"]["status"] == "cancelled")
        )

        new = StreamState.get(HalC2.Streams.state("c"), "subagent")["new"]
        assert %{"status" => "running", "completionDelivery" => %{"state" => "pending"}} = new
        refute Map.has_key?(new, "stopRequestedAt")
      end
    end

    test "leaves the task cancelled and wakes nobody" do
      delegate("running")

      hook_with(fn
        :cancelling, _ ->
          end_child("interrupted")
          Delegation.finished("c", "cr", "interrupted")

        _, _ ->
          :ok
      end)

      assert {:ok, %{"status" => "cancelled"}} = Delegation.cancel("p", "task")
      assert %{"status" => "cancelled", "completionDelivery" => %{"state" => "disposed"}} = task()
      refute woken?()
    end

    test "cancels what the child has queued before it interrupts, and is not refused for it" do
      delegate("queued")
      test = self()

      hook_with(fn
        :cancelling, _ ->
          send(test, {:at_interrupt, StreamState.get(HalC2.Streams.state("c"), "run")["cr"]})

        _, _ ->
          :ok
      end)

      assert {:ok, %{"status" => "cancelled"}} = Delegation.cancel("p", "task")
      assert_received {:at_interrupt, %{"status" => "cancelled"}}
    end

    # Upstream #24299: an agent's `task_cancel` read as the user's stop.
    test "a cancel an agent asked for names the agent in the child's interrupt request" do
      delegate("running")

      assert {:ok, %{"status" => "cancelled"}} =
               Delegation.cancel("p", "task", requested_by: "agent")

      request =
        "c"
        |> HalC2.Streams.ensure()
        |> HalC2.Streams.Server.state()
        |> StreamState.get("turn-item")
        |> Map.get("turn-item:run:cr:signal:interrupt-request")

      assert request["stoppedBy"] == "agent"
    end

    test "a cancel the user asked for names the user in the child's interrupt request" do
      delegate("running")

      assert {:ok, %{"status" => "cancelled"}} = Delegation.cancel("p", "task")

      request =
        "c"
        |> HalC2.Streams.ensure()
        |> HalC2.Streams.Server.state()
        |> StreamState.get("turn-item")
        |> Map.get("turn-item:run:cr:signal:interrupt-request")

      assert request["stoppedBy"] == "user"
    end

    test "is refused for a task that already ended" do
      delegate("completed")
      Delegation.finished("c", "cr", "completed")
      assert task()["status"] == "completed"

      assert {:error, "task_not_cancellable", _} = Delegation.cancel("p", "task")
      assert task()["status"] == "completed"
    end
  end

  describe "a task whose child has nothing left running (upstream #22581)" do
    test "is cancelled, though nothing is interrupted, and wakes nobody" do
      delegate("completed")
      assert task()["status"] == "running"

      assert {:ok, %{"status" => "cancelled"}} = Delegation.cancel("p", "task")
      assert %{"status" => "cancelled", "completionDelivery" => %{"state" => "disposed"}} = task()
      assert item()["status"] == "cancelled"
      refute woken?()
    end
  end

  describe "a cancel whose interrupt does not stop the child (hal-c2#510)" do
    test "cancels the task and says the child still works, and why" do
      delegate("running")

      {:ok, _} =
        HalC2.Streams.commit("c", :thread, [
          {"run", "cr", %{"s" => %{"providerInstanceId" => "codex"}}}
        ])

      refusing_runtime("c", "Codex could not stop the turn.")

      assert {:ok,
              %{"status" => "cancelled", "interruptFailed" => "Codex could not stop the turn."}} =
               Delegation.cancel("p", "task")

      assert %{"status" => "running"} =
               "c" |> HalC2.Streams.state() |> StreamState.get("run") |> Map.get("cr")

      refute woken?()
    end

    test "says nothing more when the interrupt stopped it" do
      delegate("running")

      hook_with(fn
        :cancelling, _ ->
          end_child("interrupted")
          Delegation.finished("c", "cr", "interrupted")

        _, _ ->
          :ok
      end)

      assert {:ok, %{"status" => "cancelled"} = status} = Delegation.cancel("p", "task")
      refute Map.has_key?(status, "interruptFailed")
    end

    test "ends an undriven child run as interrupted when no provider owns it (hal-c2#2108)" do
      start_supervised!(HalC2.Orchestration.TurnWatch)
      delegate("running")

      {:ok, _} =
        HalC2.Streams.commit("c", :thread, [
          {"run", "cr", %{"s" => %{"providerInstanceId" => "codex"}}},
          {"turn-item", "turn-item:bg",
           %{
             "s" => %{
               "id" => "turn-item:bg",
               "runId" => "cr",
               "ordinal" => 1,
               "type" => "command",
               "status" => "running",
               "createdAt" => @at,
               "updatedAt" => @at
             }
           }}
        ])

      assert {:ok, %{"status" => "cancelled"} = status} = Delegation.cancel("p", "task")
      refute Map.has_key?(status, "interruptFailed")

      state = HalC2.Streams.state("c")
      assert %{"status" => "interrupted"} = StreamState.get(state, "run")["cr"]
      assert %{"status" => "interrupted"} = StreamState.get(state, "turn-item")["turn-item:bg"]
      refute woken?()
    end
  end

  # Stands in for Codex: its runtimes take every turn, and none ends.
  defp working_provider do
    pid = spawn_link(&take_calls/0)
    Process.register(pid, HalC2.Codex.Supervisor)
  end

  defp take_calls do
    receive do
      {:"$gen_call", from, {:start_child, _spec}} -> GenServer.reply(from, {:ok, self()})
      {:"$gen_call", from, _call} -> GenServer.reply(from, :ok)
    end

    take_calls()
  end

  # Stands in for `thread_id`'s Codex runtime, refusing every stop with `reason`.
  defp refusing_runtime(thread_id, reason) do
    test = self()

    spawn_link(fn ->
      {:ok, _} = Registry.register(HalC2.Codex.Registry, thread_id, nil)
      send(test, :registered)
      refuse_calls(reason)
    end)

    assert_receive :registered
  end

  defp refuse_calls(reason) do
    receive do
      {:"$gen_call", from, _call} -> GenServer.reply(from, {:error, reason})
    end

    refuse_calls(reason)
  end

  describe "the user stopping a child that never started a run" do
    test "cancels its task and wakes nobody" do
      delegate("running", %{"childThreadId" => "c0"})

      {:ok, _} =
        HalC2.Streams.commit("c0", :thread, [
          thread("c0", %{
            "lineage" => %{"relationshipToParent" => "subagent", "parentThreadId" => "p"}
          })
        ])

      assert :ok = Delegation.child_stopped("c0")
      assert %{"status" => "cancelled", "completionDelivery" => %{"state" => "disposed"}} = task()
      refute woken?()
    end

    test "leaves a task whose child has a run to settle the usual way" do
      delegate("running")
      assert :ok = Delegation.child_stopped("c")
      assert task()["status"] == "running"
    end
  end

  describe "the user stopping a child whose task already ended" do
    # A client that missed the end still showed the child working, and its Stop failed
    # with "no running turn" (hal-c2/hal-c2#2432).
    test "answers the Stop and sends the task's state again" do
      delegate("completed", %{"status" => "completed", "completedAt" => @at})
      before = HalC2.Streams.state("p").seq

      assert {:ok, _} =
               HalC2.Orchestration.dispatch(%{
                 "type" => "run.interrupt",
                 "threadId" => "c",
                 "stopDelegated" => true
               })

      assert HalC2.Streams.state("p").seq > before
      assert %{"status" => "completed"} = task()
      refute woken?()
    end

    test "is left to its run while the child still works" do
      delegate("running", %{"status" => "completed", "completedAt" => @at})
      before = HalC2.Streams.state("p").seq
      assert :ok = Delegation.child_stopped("c")
      assert HalC2.Streams.state("p").seq == before
    end
  end

  # Stopping what a thread delegated interrupts each child the same way, so a task whose
  # child was never made, or is gone, crashed its cancel halfway.
  describe "stopping a task whose child thread does not exist" do
    test "cancels the task and leaves no stop to finish" do
      delegate("running", %{"childThreadId" => "gone"})

      assert {:ok, %{"status" => "cancelled"}} = Delegation.cancel("p", "task")
      refute is_map_key(task(), "stopRequestedAt")
    end

    test "says a thread that does not exist has nothing to stop" do
      assert {:error, "no running turn"} =
               HalC2.Orchestration.dispatch(%{
                 "type" => "run.interrupt",
                 "threadId" => "gone",
                 "stopDelegated" => true
               })
    end
  end

  # A provider's own subagent the child's run `cr` left running: its provider never
  # reported it ended (upstream #32307).
  defp stale_item do
    {:ok, _} =
      HalC2.Streams.commit("c", :thread, [
        {"turn-item", "turn-item:native-agent-1",
         %{
           "s" => %{
             "id" => "turn-item:native-agent-1",
             "nodeId" => "turn-item:native-agent-1",
             "runId" => "cr",
             "ordinal" => 2,
             "type" => "subagent",
             "status" => "running",
             "nativeItemRef" => %{"driver" => "codex", "nativeId" => "native-agent-1"}
           }
         }}
      ])

    :ok
  end

  # The Agents panel's Stop of the child's run `run_id`, with what it delegated.
  defp stop_task(run_id \\ "cr", extra \\ %{"stopDelegated" => true}) do
    HalC2.Orchestration.dispatch(
      Map.merge(%{"type" => "run.interrupt", "threadId" => "c", "runId" => run_id}, extra)
    )
  end

  describe "the user's Stop of a child whose task a stale item holds open (upstream #32307)" do
    # The Stop of a failed run answers that it is not interruptible.
    test "ends the task of a child whose run failed" do
      delegate("failed")
      stale_item()
      assert {:ok, _} = stop_task()
      assert task()["status"] == "failed"
    end

    test "ends the task with the child's answer" do
      delegate("completed")
      answered("m1", "cr", "Done.")
      stale_item()

      assert {:ok, _} = stop_task()
      assert %{"status" => "completed", "result" => "Done."} = task()
      assert woken?()
    end

    test "leaves it open while a background command of the child still runs" do
      delegate("completed")
      stale_item()
      background("running")

      assert {:ok, _} = stop_task()
      assert task()["status"] == "running"

      background("completed")
      assert {:ok, _} = stop_task()
      assert task()["status"] == "completed"
    end

    test "whose provider refused to stop background work fails, and the task stays cancellable" do
      delegate("completed")
      stale_item()
      refusing_runtime("c", "Codex background terminal remained active after termination.")

      assert {:error, "Codex background terminal remained active after termination."} =
               stop_task()

      assert task()["status"] == "running"
      refute woken?()

      assert {:ok, %{"status" => "cancelled"}} = Delegation.cancel("p", "task")
    end

    test "that is a plain interrupt, without what the run delegated, leaves the task open" do
      delegate("completed")
      stale_item()

      assert {:ok, _} = stop_task("cr", %{})
      assert task()["status"] == "running"
    end

    test "of the run before a follow-up leaves the follow-up's task open" do
      delegate("completed", %{
        "status" => "completed",
        "completedAt" => @at,
        "providerInstanceId" => "codex",
        "completionDelivery" => %{"state" => "delivered", "observedByRunId" => "pr"}
      })

      assert {{:ok, _}, id} = Delegation.follow_up("p", "c", "um2", "more", fn -> {:ok, %{}} end)

      {:ok, _} =
        HalC2.Streams.commit("c", :thread, [
          run("cr2", 2, "completed", %{"completedAt" => @at, "userMessageId" => "um2"})
        ])

      stale_item()

      # A Stop sent before the follow-up, arriving after its run: nothing left to stop.
      assert {:error, "no running turn"} = stop_task("cr")
      follow_up = "p" |> HalC2.Streams.state() |> StreamState.get("subagent") |> Map.get(id)
      assert follow_up["status"] == "running"

      assert {:ok, _} = stop_task("cr2")
      follow_up = "p" |> HalC2.Streams.state() |> StreamState.get("subagent") |> Map.get(id)
      assert follow_up["status"] == "completed"
    end

    test "hands the child's pull requests to the caller before its result names them" do
      delegate("completed")
      :ok = link_child()
      stale_item()

      assert {:ok, _} = stop_task()
      assert links("c") == []
      assert [%{"number" => 7, "source" => "agent"}] = links("p")
      assert %{"status" => "completed", "result" => result} = task()
      assert result =~ "Pull requests handed to you to watch: acme/app#7"
    end
  end

  # A request the child's run `cr` stops on, or with `capability` "message" a question
  # it asked as it works on.
  defp request(kind, capability \\ "live") do
    {:ok, _} =
      HalC2.Streams.commit("c", :thread, [
        {"node", "node:cr", %{"s" => %{"id" => "node:cr", "runId" => "cr"}}},
        {"runtime-request", "req",
         %{
           "s" => %{
             "id" => "req",
             "kind" => kind,
             "status" => "pending",
             "nodeId" => "node:cr",
             "responseCapability" => %{"type" => capability}
           }
         }}
      ])

    :ok
  end

  describe "a task's status" do
    test "tells the caller to end its turn while the task works on and will wake it" do
      delegate("running")
      assert {:ok, %{"next" => next} = status} = Delegation.task_status("p", "task")
      assert next =~ "end your turn"
      refute Map.has_key?(status, "pendingRequest")
      assert Delegation.working_task?("p", "c")
    end

    test "does not once the task ended, or when the caller waits on it" do
      delegate("completed")
      Delegation.finished("c", "cr", "completed")
      assert {:ok, status} = Delegation.task_status("p", "task")
      refute Map.has_key?(status, "next")
      refute Delegation.working_task?("p", "c")

      delegate("running", %{"completionWake" => "settled_only"})
      assert {:ok, status} = Delegation.task_status("p", "task")
      refute Map.has_key?(status, "next")
    end

    test "names the request its child's run stops on, and does not tell the caller to end its turn" do
      delegate("running")
      request("command")

      assert {:ok, %{"pendingRequest" => pending} = status} = Delegation.task_status("p", "task")

      assert Map.delete(pending, "next") == %{
               "requestId" => "req",
               "kind" => "command",
               "runId" => "cr"
             }

      assert pending["next"] =~ "hal_c2_pending_request_respond"
      assert pending["next"] =~ "requestId req"
      refute Map.has_key?(status, "next")
    end

    test "is not blocked by a question the child asked as it works on" do
      delegate("running")
      request("user_input", "message")

      assert {:ok, %{"next" => _} = status} = Delegation.task_status("p", "task")
      refute Map.has_key?(status, "pendingRequest")
    end
  end

  describe "a wait whose caller's stream server stops (hal-c2#515)" do
    test "follows the stream's next server and returns on the task's end" do
      delegate("running", %{"completionWake" => "settled_only"})
      test = self()

      hook_with(fn
        :waiting, _ -> send(test, :waiting)
        _, _ -> :ok
      end)

      waiter = Task.async(fn -> Delegation.wait("p", "task", 600_000) end)
      assert_receive :waiting
      # The task's end lands on the caller's stream: a wait that lost its subscription
      # with the server would not hear of it.
      :ok = HalC2.Streams.stop("p")
      assert_receive :waiting

      end_child("completed")
      Delegation.finished("c", "cr", "completed")

      assert {:ok, %{"status" => "completed"} = answer} = Task.await(waiter)
      refute answer["waitTimedOut"]
    end
  end

  describe "wait cleanup when following or advancing fails" do
    test "cleans up earlier monitors, subscriptions, and wait mark if follow fails partway" do
      delegate("running", %{"completionWake" => "settled_only"})

      Application.put_env(
        :hal_c2,
        :streams_hook,
        {__MODULE__, :fail_on_stream, ["c"]}
      )

      on_exit(fn -> Application.delete_env(:hal_c2, :streams_hook) end)

      {:monitors, before_monitors} = Process.info(self(), :monitors)

      assert_raise RuntimeError, "injected stream failure", fn ->
        Delegation.begin_wait("p", "task", 60_000)
      end

      assert Registry.lookup(Delegation.Waits, "task") == []
      {:monitors, after_monitors} = Process.info(self(), :monitors)
      assert after_monitors == before_monitors
      %{subscribers: subs} = :sys.get_state(HalC2.Streams.ensure("p"))
      refute Map.has_key?(subs, self())
    end

    test "cleans up the new monitor ref when step_wait fails after re-following a restarted stream" do
      delegate("running", %{"completionWake" => "settled_only"})
      {:monitors, before_monitors} = Process.info(self(), :monitors)

      assert {:receive, _, _, state} = Delegation.begin_wait("p", "task", 60_000)
      :ok = HalC2.Streams.stop("p")

      assert_receive {:DOWN, ref, :process, _, _} = down
      assert Map.has_key?(state.followed, ref)

      hook_with(fn
        :waiting, _ -> raise "injected advance failure"
        _, _ -> :ok
      end)

      assert_raise RuntimeError, "injected advance failure", fn ->
        Delegation.step_wait(state, {:message, down})
      end

      assert Registry.lookup(Delegation.Waits, "task") == []
      {:monitors, after_monitors} = Process.info(self(), :monitors)
      assert after_monitors == before_monitors

      for id <- ["p", "c"] do
        %{subscribers: subs} = :sys.get_state(HalC2.Streams.ensure(id))
        refute Map.has_key?(subs, self())
      end
    end
  end

  def fail_on_stream(target, :ensured, target), do: raise("injected stream failure")
  def fail_on_stream(_target, _stage, _stream_id), do: :ok

  describe "a wait on a task whose child stops on an approval" do
    test "returns with the request, and the task's end wakes the caller" do
      delegate("running", %{"completionWake" => "settled_only"})
      test = self()

      waiter = Task.async(fn -> Delegation.wait("p", "task", 600_000) end)
      # Before or after the wait first reads the task, it returns on the request.
      hook_with(fn stage, _ -> send(test, stage) end)
      request("command")

      assert {:ok, %{"status" => "running", "pendingRequest" => %{"requestId" => "req"}} = answer} =
               Task.await(waiter)

      assert_received :expiring
      refute answer["waitTimedOut"]
      assert task()["completionWake"] == "always"
    end
  end

  # An open background command of the child's run, as a provider leaves it when its
  # turn ends with the command still running.
  defp background(status) do
    {:ok, _} =
      HalC2.Streams.commit("c", :thread, [
        {"turn-item", "turn-item:bg",
         %{
           "s" => %{
             "id" => "turn-item:bg",
             "runId" => "cr",
             "ordinal" => 1,
             "type" => "command_execution",
             "status" => status,
             "input" => "npm run dev"
           }
         }}
      ])

    :ok
  end

  defp answered(message_id, run_id, text) do
    {:ok, _} =
      HalC2.Streams.commit("c", :thread, [
        {"message", message_id,
         %{"s" => %{"id" => message_id, "runId" => run_id, "role" => "assistant", "text" => text}}}
      ])

    :ok
  end

  describe "a task whose child ends a turn with background work running (hal-c2/hal-c2#508)" do
    test "waits for the work and the turn after it, and settles once with the last answer" do
      delegate("completed")
      answered("m1", "cr", "Started the build.")
      background("running")

      Delegation.finished("c", "cr", "completed")
      assert task()["status"] == "running"
      refute woken?()
      assert {:ok, %{"workState" => "waiting_for_children"}} = Delegation.task_status("p", "task")

      # The work ends ahead of the provider's wake run: nothing settles in between.
      background("completed")
      {:ok, _} = HalC2.Streams.commit("c", :thread, [run("cr2", 2, "running")])
      Delegation.finished("c", "cr", "completed")
      assert task()["status"] == "running"
      assert {:ok, %{"workState" => "working"}} = Delegation.task_status("p", "task")

      answered("m2", "cr2", "The tests pass.")

      {:ok, _} =
        HalC2.Streams.commit("c", :thread, [run("cr2", 2, "completed", %{"completedAt" => @at})])

      Delegation.finished("c", "cr2", "completed")
      Delegation.finished("c", "cr2", "completed")

      assert %{"status" => "completed", "result" => "The tests pass."} = task()
      assert woken?()
      assert {:ok, %{"workState" => "result_available"}} = Delegation.task_status("p", "task")
    end

    test "keeps the last answer when a later turn says nothing or is rolled back" do
      delegate("completed")
      answered("m1", "cr", "The tests pass.")

      {:ok, _} =
        HalC2.Streams.commit("c", :thread, [
          run("cr2", 2, "completed", %{"completedAt" => @at}),
          run("cr3", 3, "rolled_back", %{"completedAt" => @at})
        ])

      answered("m3", "cr3", "Never mind.")
      Delegation.finished("c", "cr2", "completed")

      assert %{"status" => "completed", "result" => "The tests pass."} = task()
    end
  end

  # Found by the delegation property: the periodic check met a child between its
  # creation and its first run, and settled the task cancelled.
  describe "a task whose child has not started its first run" do
    test "is not settled by a check for a quiet child" do
      delegate("running", %{"childThreadId" => "c0"})

      {:ok, _} =
        HalC2.Streams.commit("c0", :thread, [
          thread("c0", %{
            "lineage" => %{"relationshipToParent" => "subagent", "parentThreadId" => "p"}
          })
        ])

      assert :ok = Delegation.settle_if_quiet("c0")
      assert task()["status"] == "running"
      refute woken?()
    end
  end

  describe "a report that raises" do
    test "is retried and settles the task" do
      delegate("completed")
      {:ok, counter} = Agent.start_link(fn -> 0 end)

      hook_with(fn
        :reporting, _ ->
          if Agent.get_and_update(counter, &{&1, &1 + 1}) == 0, do: raise("busy")

        _, _ ->
          :ok
      end)

      assert Delegation.report("c", "cr", "completed", 2, 0) == :ok
      assert Agent.get(counter, & &1) == 2
      assert task()["status"] == "completed"
    end

    # hal-c2/hal-c2#2123: the reports run under `HalC2.Streams.Tasks`, which a restart
    # of the stream registry must leave alone, or the retry dies with it.
    test "is retried across a restart of the stream registry and settles the task" do
      delegate("completed")
      test = self()
      {:ok, counter} = Agent.start_link(fn -> 0 end)

      hook_with(fn
        :reporting, _ ->
          if Agent.get_and_update(counter, &{&1, &1 + 1}) == 0 do
            send(test, {:reporting, self()})
            # The registry restarts under the first attempt's check.
            receive do: (:restarted -> exit(:registry_restarted))
          end

        _, _ ->
          :ok
      end)

      {:ok, reporter} =
        HalC2.Streams.Tasks.start(fn -> Delegation.report("c", "cr", "completed", 2, 0) end)

      ref = Process.monitor(reporter)
      assert_receive {:reporting, ^reporter}

      HalC2.Test.StreamsRegistry.crash!()
      send(reporter, :restarted)
      assert_receive {:DOWN, ^ref, :process, ^reporter, :normal}, 5_000
      assert Agent.get(counter, & &1) == 2
      assert task()["status"] == "completed"
    end
  end

  # `p`, itself working on `ptask` for `g`, with nothing left but the task in `c`: once
  # that ends, so does `ptask`. Neither result wakes its caller.
  defp delegate_nested do
    disposed = %{"state" => "disposed", "observedByRunId" => nil}
    delegate("completed", %{"completionDelivery" => disposed})

    {:ok, _} =
      HalC2.Streams.commit("g", :thread, [
        thread("g"),
        run("gr", 1, "running"),
        {"subagent", "ptask",
         %{
           "s" => %{
             "id" => "ptask",
             "origin" => "app_owned",
             "childThreadId" => "p",
             "completionDelivery" => disposed,
             "status" => "running",
             "runId" => "gr",
             "startedAt" => @at
           }
         }},
        {"node", "ptask",
         %{"s" => %{"id" => "ptask", "kind" => "subagent", "status" => "running"}}}
      ])

    {:ok, _} =
      HalC2.Streams.commit("p", :thread, [
        thread("p", %{
          "runtimeMode" => "full-access",
          "interactionMode" => "default",
          "lineage" => %{"relationshipToParent" => "subagent", "parentThreadId" => "g"}
        }),
        run("pr", 1, "completed", %{"completedAt" => @at})
      ])

    :ok
  end

  defp task(parent_id, task_id) do
    parent_id
    |> HalC2.Streams.ensure()
    |> HalC2.Streams.Server.state()
    |> StreamState.get("subagent")
    |> Map.get(task_id)
  end

  describe "a report whose check of the caller's own task fails" do
    test "checks the caller again when retried, though its own task has ended" do
      delegate_nested()
      {:ok, counter} = Agent.start_link(fn -> 0 end)

      hook_with(fn
        :settling, "p" ->
          if Agent.get_and_update(counter, &{&1, &1 + 1}) == 0, do: exit(:busy)

        _, _ ->
          :ok
      end)

      assert Delegation.report("c", "cr", "completed", 2, 0) == :ok
      assert task()["status"] == "completed"
      assert task("g", "ptask")["status"] == "completed"
    end
  end

  describe "the periodic check meeting a thread that fails" do
    test "settles the other quiet tasks and still answers" do
      Application.put_env(:hal_c2, :idle_session_check_ms, nil)
      on_exit(fn -> Application.delete_env(:hal_c2, :idle_session_check_ms) end)

      delegate("completed")

      {:ok, _} =
        HalC2.Streams.commit("p", :thread, [
          {"subagent", "task2",
           %{
             "s" => %{
               "id" => "task2",
               "origin" => "app_owned",
               "childThreadId" => "c2",
               "completionDelivery" => %{"state" => "disposed", "observedByRunId" => nil},
               "status" => "running",
               "runId" => "pr",
               "startedAt" => @at
             }
           }},
          {"node", "task2",
           %{"s" => %{"id" => "task2", "kind" => "subagent", "status" => "running"}}}
        ])

      {:ok, _} =
        HalC2.Streams.commit("c2", :thread, [
          thread("c2", %{
            "lineage" => %{"relationshipToParent" => "subagent", "parentThreadId" => "p"}
          }),
          run("c2r", 1, "completed", %{"completedAt" => @at})
        ])

      for id <- ~w(p c c2), do: id |> HalC2.Streams.ensure() |> HalC2.Streams.Server.flush_shell()

      hook_with(fn
        :settling, "c" -> exit(:busy)
        _, _ -> :ok
      end)

      pid = start_supervised!(HalC2.Orchestration.IdleSessions)

      assert HalC2.Orchestration.IdleSessions.check() == []
      assert Process.whereis(HalC2.Orchestration.IdleSessions) == pid
      assert task()["status"] == "running"
      assert task("p", "task2")["status"] == "completed"
    end

    test "leaves alone a child whose task ended and that has no pull requests to hand over" do
      Application.put_env(:hal_c2, :idle_session_check_ms, nil)
      on_exit(fn -> Application.delete_env(:hal_c2, :idle_session_check_ms) end)

      delegate("completed")

      {:ok, _} =
        HalC2.Streams.commit("p", :thread, [
          {"subagent", "task2",
           %{
             "s" => %{
               "id" => "task2",
               "origin" => "app_owned",
               "childThreadId" => "c2",
               "completionDelivery" => %{"state" => "delivered", "observedByRunId" => nil},
               "status" => "completed",
               "runId" => "pr",
               "startedAt" => @at,
               "completedAt" => @at
             }
           }}
        ])

      {:ok, _} =
        HalC2.Streams.commit("c2", :thread, [
          thread("c2", %{
            "lineage" => %{"relationshipToParent" => "subagent", "parentThreadId" => "p"}
          }),
          run("c2r", 1, "completed", %{"completedAt" => @at})
        ])

      for id <- ~w(p c c2), do: id |> HalC2.Streams.ensure() |> HalC2.Streams.Server.flush_shell()
      {:ok, checked} = Agent.start_link(fn -> [] end)

      hook_with(fn
        :settling, id -> Agent.update(checked, &[id | &1])
        _, _ -> :ok
      end)

      start_supervised!(HalC2.Orchestration.IdleSessions)
      HalC2.Orchestration.IdleSessions.check()

      # Checking an ended task's child read it every check, keeping it loaded for as
      # long as its caller waited.
      checked = Agent.get(checked, & &1)
      assert "c" in checked
      refute "c2" in checked
      assert task()["status"] == "completed"
    end
  end

  # Called by `TurnWriter.abandon/5` when an end of the same run holds its lock.
  def busy(_run_id), do: exit(:busy)

  describe "the periodic check meeting a thread whose abandoned run cannot be ended (hal-c2#541)" do
    test "ends the other threads' runs and settles their quiet tasks" do
      Application.put_env(:hal_c2, :idle_session_check_ms, nil)
      Application.put_env(:hal_c2, :abandon_hook, {__MODULE__, :busy, []})

      on_exit(fn ->
        Application.delete_env(:hal_c2, :idle_session_check_ms)
        Application.delete_env(:hal_c2, :abandon_hook)
      end)

      start_supervised!(HalC2.Orchestration.TurnWatch)
      delegate("completed")
      # The caller's own turn is driven: it waits on the task.
      HalC2.Orchestration.TurnWatch.claim("p", "pr")

      for id <- ~w(a b) do
        {:ok, _} =
          HalC2.Streams.commit(id, :thread, [
            thread(id),
            run(id <> "r", 1, "running", %{"rootNodeId" => "node:root:" <> id})
          ])
      end

      for id <- ~w(p c a b),
          do: id |> HalC2.Streams.ensure() |> HalC2.Streams.Server.flush_shell()

      # Another end of "ar" holds it: this one waits, and the wait exits.
      holder = spawn(fn -> Process.sleep(:infinity) end)
      on_exit(fn -> Process.exit(holder, :kill) end)

      true =
        :global.set_lock({{HalC2.Orchestration.TurnWriter, :abandon, "ar"}, holder}, [node()])

      pid = start_supervised!(HalC2.Orchestration.IdleSessions)

      assert HalC2.Orchestration.IdleSessions.check() == []
      assert Process.whereis(HalC2.Orchestration.IdleSessions) == pid
      assert run_status("a", "ar") == "running"
      assert run_status("b", "br") == "failed"
      assert task()["status"] == "completed"
    end
  end

  describe "the periodic check meeting a subagent whose process went with background work open (hal-c2#525)" do
    test "ends the work and settles the task interrupted" do
      Application.put_env(:hal_c2, :idle_session_check_ms, nil)
      on_exit(fn -> Application.delete_env(:hal_c2, :idle_session_check_ms) end)

      delegate("completed")
      answered("m1", "cr", "Started the build.")
      background("running")
      Delegation.finished("c", "cr", "completed")
      assert task()["status"] == "running"

      for id <- ~w(p c), do: id |> HalC2.Streams.ensure() |> HalC2.Streams.Server.flush_shell()
      start_supervised!(HalC2.Orchestration.IdleSessions)
      HalC2.Orchestration.IdleSessions.check()

      assert %{"status" => "interrupted", "result" => "Started the build."} = task()

      assert %{"status" => "interrupted"} =
               "c"
               |> HalC2.Streams.state()
               |> StreamState.get("turn-item")
               |> Map.get("turn-item:bg")
    end

    test "leaves the work of a subagent whose process is still up" do
      Application.put_env(:hal_c2, :idle_session_check_ms, nil)
      on_exit(fn -> Application.delete_env(:hal_c2, :idle_session_check_ms) end)

      # Not idle long enough to release: the check only looks at it.
      Application.put_env(:hal_c2, :session_max_pin_ms, :timer.hours(24 * 3650))
      on_exit(fn -> Application.delete_env(:hal_c2, :session_max_pin_ms) end)

      delegate("completed")
      background("running")
      {:ok, _} = Registry.register(HalC2.Codex.Registry, "c", nil)

      for id <- ~w(p c), do: id |> HalC2.Streams.ensure() |> HalC2.Streams.Server.flush_shell()
      start_supervised!(HalC2.Orchestration.IdleSessions)
      HalC2.Orchestration.IdleSessions.check()

      assert task()["status"] == "running"

      assert %{"status" => "running"} =
               "c"
               |> HalC2.Streams.state()
               |> StreamState.get("turn-item")
               |> Map.get("turn-item:bg")
    end
  end

  defp run_status(thread_id, run_id),
    do:
      thread_id
      |> HalC2.Streams.state()
      |> StreamState.get("run")
      |> Map.get(run_id)
      |> Map.get("status")

  describe "a task whose result is delivered" do
    test "is never recorded as delivered before its result message, so a crash cannot part them" do
      delegate("completed")

      Delegation.finished("c", "cr", "completed")

      # The log in order: the first moment the task reads delivered, the message exists.
      kinds =
        HalC2.Store.path()
        |> HalC2.Store.reduce_stream("p", 0, [], &[&1 | &2])
        |> Enum.reverse()
        |> Enum.flat_map(fn
          %{kind: "run", patch: %{"s" => %{"userMessageId" => "message:delegate-result:task"}}} ->
            [:message]

          %{kind: "subagent", patch: %{"completionDelivery" => %{"state" => "delivered"}}} ->
            [:delivered]

          %{
            kind: "subagent",
            patch: %{"s" => %{"completionDelivery" => %{"state" => "delivered"}}}
          } ->
            [:delivered]

          _ ->
            []
        end)

      assert kinds == [:message, :delivered]
      assert woken?()
    end

    # PR #2919 review: a wake keeps the flow provenance of the run that started its
    # task, so a chain of wakes longer than the origin walk still counts as the flow's.
    test "carries the flow provenance of the run that started its task" do
      delegate("completed")

      {:ok, _} =
        HalC2.Streams.commit("p", :thread, [
          run("pr", 1, "running", %{"userMessageId" => "m-pr"}),
          {"message", "m-pr",
           %{"s" => %{"id" => "m-pr", "runId" => "pr", "role" => "user", "flowId" => "flow-a"}}}
        ])

      Delegation.finished("c", "cr", "completed")

      assert %{"flowId" => "flow-a", "fromFlow" => true} = wake_message()
    end

    test "carries no flow provenance when the run that started its task is a person's" do
      delegate("completed")
      Delegation.finished("c", "cr", "completed")

      message = wake_message()
      refute Map.has_key?(message, "flowId")
      refute Map.has_key?(message, "fromFlow")
    end

    # PR #3026 review: the caller's own stream decides its wake, so a walk up to the
    # flow provenance of a turn further up is another stream's read, bounded: one that
    # answers is followed, one that stalls leaves the wake a person's rather than
    # holding the caller's stream.
    test "carries the flow provenance of the grandparent's run that delegated its caller" do
      delegate("completed")
      delegated_caller()

      Delegation.finished("c", "cr", "completed")

      assert %{"flowId" => "flow-g", "fromFlow" => true} = wake_message()
    end

    test "commits its wake as a person's when the grandparent stalls" do
      Application.put_env(:hal_c2, :delegation_origin_timeout, 50)
      on_exit(fn -> Application.delete_env(:hal_c2, :delegation_origin_timeout) end)
      delegate("completed")
      delegated_caller()
      grandparent = HalC2.Streams.ensure("g")
      test = self()

      # Checked after the wake commits: whether the caller, itself a task, is quiet
      # now (its own read of the grandparent, outside any stream, waits for it).
      hook_with(fn
        :settling, "p" -> send(test, :caller_settling)
        _stage, _id -> :ok
      end)

      :ok = :sys.suspend(grandparent)

      try do
        finished = Task.async(fn -> Delegation.finished("c", "cr", "completed") end)
        assert_receive :caller_settling, 5_000

        message = wake_message()
        refute Map.has_key?(message, "flowId")
        refute Map.has_key?(message, "fromFlow")

        :ok = :sys.resume(grandparent)
        assert :ok = Task.await(finished)
      after
        if Process.alive?(grandparent), do: :sys.resume(grandparent)
      end
    end
  end

  # Caller `p` is itself a task grandparent `g` delegated from a flow's run.
  defp delegated_caller do
    {:ok, _} =
      HalC2.Streams.commit("g", :thread, [
        thread("g"),
        run("gr", 1, "running", %{"userMessageId" => "m-gr"}),
        {"message", "m-gr",
         %{"s" => %{"id" => "m-gr", "runId" => "gr", "role" => "user", "flowId" => "flow-g"}}},
        {"subagent", "task-p",
         %{
           "s" => %{
             "id" => "task-p",
             "origin" => "app_owned",
             "childThreadId" => "p",
             "status" => "running",
             "runId" => "gr"
           }
         }}
      ])

    {:ok, _} =
      HalC2.Streams.commit("p", :thread, [
        thread("p", %{
          "runtimeMode" => "full-access",
          "interactionMode" => "default",
          "lineage" => %{"relationshipToParent" => "subagent", "parentThreadId" => "g"}
        })
      ])

    :ok
  end

  defp wake_message do
    "p"
    |> HalC2.Streams.ensure()
    |> HalC2.Streams.Server.state()
    |> StreamState.get("message")
    |> Map.fetch!("message:delegate-result:task")
  end

  describe "a task that ends after two wakes for its caller's turn ended (hal-c2/hal-c2#892)" do
    setup do
      delegate("completed")

      wake = fn id, ordinal, status ->
        [
          run(id, ordinal, status, %{"userMessageId" => "message:#{id}"}),
          {"message", "message:#{id}",
           %{
             "s" => %{
               "id" => "message:#{id}",
               "runId" => id,
               "role" => "user",
               "delegatedCompletion" => %{"parentRunId" => "pr", "taskIds" => ["t-#{id}"]}
             }
           }}
        ]
      end

      {:ok, _} =
        HalC2.Streams.commit(
          "p",
          :thread,
          [run("pr", 1, "completed")] ++
            wake.("w1", 2, "completed") ++ wake.("w2", 3, "completed")
        )

      %{wake: wake}
    end

    test "wakes the caller a third time" do
      # The caller works on a turn of the user's, so the wake waits behind it.
      {:ok, _} = HalC2.Streams.commit("p", :thread, [run("u", 4, "running")])

      Delegation.finished("c", "cr", "completed")

      assert task()["completionDelivery"]["state"] == "delivered"
      assert woken?()
    end

    test "waits for a third wake still running, then wakes the caller once more", %{wake: wake} do
      {:ok, _} = HalC2.Streams.commit("p", :thread, wake.("w3", 4, "running"))

      Delegation.finished("c", "cr", "completed")
      assert task()["completionDelivery"]["state"] == "pending"
      refute woken?()

      {:ok, _} = HalC2.Streams.commit("p", :thread, [run("w3", 4, "completed")])
      {:ok, _} = HalC2.Streams.commit("p", :thread, [run("u", 5, "running")])
      Delegation.finished("p", "w3", "completed")

      assert task()["completionDelivery"]["state"] == "delivered"
      assert woken?()
    end

    # Upstream #28204: interrupting a sibling's wake disposed this result too.
    test "still wakes the caller when the wake it waited on is interrupted", %{wake: wake} do
      {:ok, _} = HalC2.Streams.commit("p", :thread, wake.("w3", 4, "running"))
      Delegation.finished("c", "cr", "completed")

      interrupt_caller(%{"runId" => "w3"})
      assert task()["completionDelivery"]["state"] == "pending"

      {:ok, _} = HalC2.Streams.commit("p", :thread, [run("w3", 4, "interrupted")])
      {:ok, _} = HalC2.Streams.commit("p", :thread, [run("u", 5, "running")])
      Delegation.finished("p", "w3", "interrupted")

      assert task()["completionDelivery"]["state"] == "delivered"
      assert woken?()
    end

    test "is not woken for once the user's Stop ends the wake it waited on", %{wake: wake} do
      {:ok, _} = HalC2.Streams.commit("p", :thread, wake.("w3", 4, "running"))
      Delegation.finished("c", "cr", "completed")

      :ok = Delegation.stop_wakes("p", "w3")
      assert task()["completionDelivery"]["state"] == "disposed"
    end
  end

  describe "what a task still owes as its caller's turn is interrupted (hal-c2#3173)" do
    defp interrupt_caller(fields),
      do:
        HalC2.Orchestration.dispatch(
          Map.merge(%{"type" => "run.interrupt", "threadId" => "p"}, fields)
        )

    defp wake_run_of_task,
      do:
        "p"
        |> HalC2.Streams.state()
        |> StreamState.list("run")
        |> Enum.find(&(&1["userMessageId"] == "message:delegate-result:task"))

    for {who, fields} <- [
          {"a client", %{}},
          {"an agent", %{"requestedBy" => "agent"}},
          {"the MC cleaning up", %{"holdQueue" => false}}
        ] do
      @fields fields

      test "is still sent when #{who} interrupts it as the task works" do
        delegate("running")
        interrupt_caller(@fields)
        assert delivery() == "pending"

        end_child("completed")
        Delegation.finished("c", "cr", "completed")
        assert delivery() == "delivered"
        assert %{"status" => "queued"} = run = wake_run_of_task()
        refute run["queueHeld"]
      end

      test "stays queued to go when #{who} interrupts it after the task ended" do
        delegate("completed")
        Delegation.finished("c", "cr", "completed")
        interrupt_caller(@fields)

        assert delivery() == "delivered"
        assert %{"status" => "queued"} = run = wake_run_of_task()
        refute run["queueHeld"]
      end
    end

    test "is given up at the user's Stop" do
      delegate("completed")
      Delegation.finished("c", "cr", "completed")
      interrupt_caller(%{"stopDelegated" => true, "stopDelegatedBy" => []})

      assert delivery() == "disposed"
      assert %{"status" => "cancelled"} = wake_run_of_task()
    end

    test "is given up at the user's Force stop, also after an agent's interrupt" do
      delegate("completed")
      Delegation.finished("c", "cr", "completed")
      interrupt_caller(%{"requestedBy" => "agent"})

      assert {:ok, _} =
               HalC2.Orchestration.dispatch(%{
                 "type" => "run.force-stop",
                 "threadId" => "p",
                 "runId" => "pr"
               })

      assert delivery() == "disposed"
      assert %{"status" => "cancelled"} = wake_run_of_task()
    end

    test "is given up at the user's Stop of a turn an agent already interrupted" do
      delegate("running")
      interrupt_caller(%{"requestedBy" => "agent"})
      interrupt_caller(%{"stopDelegated" => true, "stopDelegatedBy" => []})
      assert delivery() == "disposed"

      request =
        StreamState.get(HalC2.Streams.state("p"), "turn-item")[
          "turn-item:run:pr:signal:interrupt-request"
        ]

      assert %{"stopDelegated" => true, "holdQueue" => true} = request
    end

    # The MC stops between the interrupt and the next turn. What waited is let go only when
    # the record says it was not the user's Stop, which an earlier MC's does not say.
    for {who, recorded, held?} <- [
          {"an agent's interrupt", %{"stopDelegated" => false}, false},
          {"an interrupt an earlier MC recorded", nil, true}
        ] do
      @recorded recorded
      @held held?

      test "#{if held?, do: "waits in the queue", else: "wakes it"} after a restart that follows #{who}" do
        working_provider()
        delegate("completed")
        Delegation.finished("c", "cr", "completed")
        interrupt_caller(%{"requestedBy" => "agent"})
        request = "turn-item:run:pr:signal:interrupt-request"
        assert %{"stopDelegated" => false} = StreamState.get(caller_state(), "turn-item")[request]

        unless @recorded,
          do: commit_caller([{"turn-item", request, %{"u" => ["stopDelegated"]}}])

        for id <- ["p", "c"], do: :ok = HalC2.Streams.flush_shell(id)
        assert "p" in Recovery.run()
        assert StreamState.get(caller_state(), "run")["pr"]["status"] == "interrupted"
        Recovery.continue()

        run = wake_run_of_task()
        assert {run["queueHeld"] == true, run["status"] == "queued"} == {@held, @held}
        assert delivery() == "delivered"
      end
    end

    # hal-c2#4060: the run that brought the result was interrupted before the caller's
    # agent got it. The turn's end records both (`TurnWriter`).
    test "is sent again, once, when the run that brought it never reached the agent" do
      wake = unread_wake(%{"requestedBy" => "agent"})
      assert delivery() == "pending"

      Delegation.flush_pending("p")
      assert delivery() == "delivered"
      Delegation.flush_pending("p")
      sent = messages("message:delegate-result:")
      assert [%{"id" => "message:delegate-result:task"}, %{"id" => again}] = sent
      assert again =~ wake
    end

    test "is not sent again when the user stopped the run that brought it" do
      unread_wake(%{"stopDelegated" => true, "stopDelegatedBy" => []})
      assert delivery() == "disposed"
      Delegation.flush_pending("p")
      assert [_] = messages("message:delegate-result:")
    end

    # The caller's own turn is over and its task's wake runs, unread, until `stop` ends it
    # and the user's next message runs. Returns the wake's run.
    defp unread_wake(stop) do
      delegate("completed")
      Delegation.finished("c", "cr", "completed")
      %{"id" => wake} = wake_run_of_task()

      commit_caller([
        run("pr", 1, "completed", %{"completedAt" => @at}),
        {"run", wake, %{"s" => %{"status" => "running"}, "u" => ["queuePosition"]}}
      ])

      interrupt_caller(stop)

      _ =
        HalC2.Streams.transact("p", :thread, fn state ->
          woken = StreamState.get(state, "run")[wake]
          ended = %{"status" => "interrupted", "completedAt" => @at, "unsent" => true}

          {[{"run", wake, %{"s" => ended}}, run("u", 3, "running")] ++
             Delegation.unheard(state, woken), :ok}
        end)

      wake
    end

    defp caller_state, do: HalC2.Streams.state("p")
  end

  # Review of hal-c2#3718: a wake the caller refused was recorded as delivered, and its
  # caller never heard of the task.
  describe "a task whose caller is moving to another machine as its child ends" do
    setup do
      delegate("completed")
      moving(%{"id" => "move", "label" => "desktop"})
    end

    defp moving(move),
      do: commit_thread(%{"thread" => %{"moving" => move}}) && :ok

    defp commit_thread(%{"thread" => fields}),
      do: {:ok, _} = HalC2.Streams.commit("p", :thread, [{"thread", "p", %{"s" => fields}}])

    # The move is called off, and the caller works on a turn of the user's.
    defp stay do
      {:ok, _} =
        HalC2.Streams.commit("p", :thread, [
          {"thread", "p", %{"u" => ["moving"]}},
          run("pr", 1, "completed", %{"completedAt" => @at}),
          run("u", 2, "running")
        ])
    end

    defp delivery, do: task()["completionDelivery"]["state"]

    test "keeps the result until the caller takes it" do
      Delegation.finished("c", "cr", "completed")
      assert %{"status" => "completed"} = task()
      assert delivery() == "pending"
      refute woken?()

      # Still moving: refused again, and still owed.
      Delegation.flush_pending("p")
      assert delivery() == "pending"
      refute woken?()

      stay()
      Delegation.finished("p", "pr", "completed")
      assert delivery() == "delivered"
      assert woken?()
    end

    test "keeps the result a boot settled" do
      {:ok, _} =
        HalC2.Streams.commit("c", :thread, [run("cr", 1, "interrupted", %{"completedAt" => @at})])

      assert Delegation.reconcile("p", false) == 1
      assert %{"status" => "interrupted"} = task()
      assert delivery() == "pending"

      stay()
      Delegation.flush_pending("p")
      assert delivery() == "delivered"
      assert woken?()
    end

    test "keeps the result when asked to wake the caller for it at once" do
      {:ok, _} =
        HalC2.Streams.commit("p", :thread, [
          {"subagent", "task",
           %{
             "s" => %{
               "status" => "completed",
               "completedAt" => @at,
               "completionWake" => "settled_only",
               "completionDelivery" => %{"state" => "acknowledged", "observedByRunId" => "pr"}
             }
           }}
        ])

      :ok =
        Delegation.wake_policy(%{
          "parentThreadId" => "p",
          "taskId" => "task",
          "completionWake" => "always"
        })

      assert delivery() == "pending"
      refute woken?()

      stay()
      Delegation.flush_pending("p")
      assert delivery() == "delivered"
      assert woken?()
    end

    # hal-c2#3759: the refusal was kept as the notice's receipt, so it was never sent again.
    test "hears that its child's queue is held once it takes messages again" do
      hold_queue()
      Delegation.finished("c", "cr", "completed")
      Delegation.flush_pending("p")
      assert messages("message:delegate-held:") == []

      stay()
      Delegation.flush_pending("p")
      assert [_] = messages("message:delegate-held:")
      assert task()["status"] == "running"

      Delegation.flush_pending("p")
      Delegation.finished("c", "cr", "completed")
      assert [_] = messages("message:delegate-held:")
    end

    test "hears nothing of a queue that is not held any more" do
      hold_queue()
      Delegation.finished("c", "cr", "completed")
      {:ok, _} = HalC2.Streams.commit("c", :thread, [run("q1", 2, "running")])

      stay()
      Delegation.flush_pending("p")
      assert messages("message:delegate-held:") == []
    end

    # The child is left with only a queued message that nothing starts.
    defp hold_queue do
      {:ok, _} =
        HalC2.Streams.commit("c", :thread, [run("q1", 2, "queued", %{"queueHeld" => true})])
    end

    # Its own task waits on what it is owed, and no run of it may end again.
    test "gets it at the periodic check when it is a subagent itself" do
      Application.put_env(:hal_c2, :idle_session_check_ms, nil)
      on_exit(fn -> Application.delete_env(:hal_c2, :idle_session_check_ms) end)
      Delegation.finished("c", "cr", "completed")
      outer = %{"id" => "outer", "status" => "running"}

      {:ok, _} =
        HalC2.Streams.commit("g", :thread, [
          thread("g"),
          run("gr", 1, "running"),
          {"subagent", "outer",
           %{
             "s" =>
               Map.merge(outer, %{
                 "origin" => "app_owned",
                 "childThreadId" => "p",
                 "completionWake" => "always",
                 "completionDelivery" => %{"state" => "pending", "observedByRunId" => nil},
                 "runId" => "gr",
                 "startedAt" => @at
               })
           }},
          {"node", "outer", %{"s" => Map.put(outer, "kind", "subagent")}}
        ])

      commit_thread(%{
        "thread" => %{
          "lineage" => %{"relationshipToParent" => "subagent", "parentThreadId" => "g"}
        }
      })

      {:ok, _} =
        HalC2.Streams.commit("p", :thread, [
          {"thread", "p", %{"u" => ["moving"]}},
          run("pr", 1, "completed", %{"completedAt" => @at})
        ])

      for id <- ~w(g p c), do: :ok = HalC2.Streams.flush_shell(id)
      working_provider()
      start_supervised!(HalC2.Orchestration.IdleSessions)
      HalC2.Orchestration.IdleSessions.check()

      assert delivery() == "delivered"
      assert woken?()
    end
  end

  describe "a task whose result is delivered with a title that would break the envelope" do
    test "escapes the attributes and names the worker on the notification" do
      delegate("completed", %{"title" => ~s(Say "hi"\nnow)})

      Delegation.finished("c", "cr", "completed")

      state = "p" |> HalC2.Streams.ensure() |> HalC2.Streams.Server.state()
      message = StreamState.get(state, "message")["message:delegate-result:task"]

      assert message["text"] =~ ~s(title="Say &quot;hi&quot;&#10;now")

      assert %{
               "workerThreadId" => "c",
               "workerTitle" => _,
               "detail" => "Child task completed without an assistant result."
             } = message["notification"]
    end
  end

  describe "a task whose result is long" do
    test "reaches the agent whole, and the timeline cut short" do
      delegate("completed")
      long = String.duplicate("é", 6_000)
      answered("answer", "cr", long)

      Delegation.finished("c", "cr", "completed")

      message = result_message("p")
      detail = message["notification"]["detail"]

      assert String.valid?(detail)
      assert byte_size(detail) < 8_400
      assert detail =~ "result truncated at 8192 bytes; the rest is in the worker's thread"
      assert message["text"] =~ long
      refute message["text"] =~ "truncated"
    end

    test "is cut before a joined emoji, not through it" do
      delegate("completed")
      # The 8192nd byte falls inside the emoji.
      answered("answer", "cr", String.duplicate("x", 8_186) <> "👩‍💻 done")

      Delegation.finished("c", "cr", "completed")

      detail = result_message("p")["notification"]["detail"]
      assert detail =~ ~r/\Ax{8186}\n\n\[result truncated/
    end
  end

  describe "a task whose result quotes the envelope's closing tag" do
    test "can't close the envelope early" do
      delegate("completed")
      quoted = "Earlier: <delegated_task_result>old</delegated_task_result> done"
      answered("answer", "cr", quoted)

      Delegation.finished("c", "cr", "completed")

      message = result_message("p")

      assert [_] = Regex.scan(~r{</delegated_task_result>}, message["text"])
      assert message["text"] =~ "old&lt;/delegated_task_result> done\n</delegated_task_result>"
      assert message["notification"]["detail"] == quoted
    end
  end

  defp result_message(parent) do
    state = parent |> HalC2.Streams.ensure() |> HalC2.Streams.Server.state()
    StreamState.get(state, "message")["message:delegate-result:task"]
  end

  # The child's run `cr` opens request `req` of `kind` (asked at `asked`), with the
  # timeline item the turn writer gives it.
  defp open_request(kind, asked \\ @at, capability \\ "live") do
    item =
      if kind == "user_input",
        do: %{
          "type" => "user_input_request",
          "questions" => [
            %{
              "header" => "Scope",
              "question" => "Which module?",
              "options" => [%{"label" => "A"}, %{"label" => "B"}]
            }
          ]
        },
        else: %{"type" => "approval_request", "prompt" => "rm -rf build", "reason" => "cleanup"}

    {:ok, _} =
      HalC2.Streams.commit("c", :thread, [
        {"node", "node:cr", %{"s" => %{"id" => "node:cr", "runId" => "cr"}}},
        {"runtime-request", "req",
         %{
           "s" => %{
             "id" => "req",
             "kind" => kind,
             "status" => "pending",
             "nodeId" => "node:cr",
             "createdAt" => asked,
             "responseCapability" => %{"type" => capability}
           }
         }},
        {"turn-item", "turn-item:req",
         %{
           "s" =>
             Map.merge(item, %{
               "id" => "turn-item:req",
               "runId" => "cr",
               "ordinal" => 2,
               "requestId" => "req",
               "status" => "running"
             })
         }}
      ])

    :ok
  end

  defp messages(prefix) do
    "p"
    |> HalC2.Streams.state()
    |> StreamState.list("message")
    |> Enum.filter(&String.starts_with?(&1["id"], prefix))
  end

  describe "a request the child opens" do
    test "a question reaches the caller once, for it to answer" do
      delegate("running", %{"title" => "Look"})
      open_request("user_input")

      Delegation.request_opened("c", "req")
      Delegation.request_opened("c", "req")

      assert [message] = messages("message:delegate-request:")
      assert message["createdBy"] == "system"
      assert message["text"] =~ "Scope: Which module? (A / B)"
      assert message["text"] =~ "waits on your answer"
      assert message["text"] =~ "hal_c2_pending_request_respond (threadId c, requestId req)"
      assert message["notification"]["summary"] == "Look asks a question"
      assert message["notification"]["workerThreadId"] == "c"
    end

    test "a question that does not stop the child says it keeps working" do
      delegate("running", %{"title" => "Look"})
      open_request("user_input", @at, "message")

      Delegation.request_opened("c", "req")

      assert [%{"text" => text}] = messages("message:delegate-request:")
      assert text =~ "The subagent keeps working meanwhile. Read the question with"
      refute text =~ "waits on your answer"
    end

    test "told twice at once, a request still reaches the caller once" do
      delegate("running")
      open_request("user_input")

      for _ <- 1..4 do
        Task.async(fn -> Delegation.request_opened("c", "req") end)
      end
      |> Task.await_many()

      assert [_] = messages("message:delegate-request:")
    end

    test "a request the caller's wait returned is not told again" do
      delegate("running")
      open_request("user_input")

      assert {:ok, %{"pendingRequest" => %{"requestId" => "req"}}} =
               Delegation.wait("p", "task", 1_000)

      Delegation.request_opened("c", "req")
      assert messages("message:delegate-request:") == []
    end

    test "a task that wakes only an idle caller still tells it of a request" do
      # As `delegated_task.request` and a waited-for delegation leave a task.
      delegate("running", %{"completionWake" => "settled_only"})
      open_request("user_input")
      Delegation.request_opened("c", "req")

      assert [_] = messages("message:delegate-request:")
    end

    test "a request opened while the caller waits is the wait's to tell" do
      delegate("running")
      open_request("user_input")
      me = self()

      hook_with(fn
        :expiring, "task" ->
          Delegation.request_opened("c", "req")
          send(me, {:during_wait, messages("message:delegate-request:")})

        _stage, _id ->
          :ok
      end)

      assert {:ok, %{"pendingRequest" => %{"requestId" => "req"}}} =
               Delegation.wait("p", "task", 1_000)

      assert_received {:during_wait, []}
      assert messages("message:delegate-request:") == []
    end

    test "a request opened as the wait gives up comes back with it, and is not told again" do
      delegate("running")

      hook_with(fn
        :expiring, "task" ->
          open_request("user_input")
          Delegation.request_opened("c", "req")

        _stage, _id ->
          :ok
      end)

      assert {:ok, %{"waitTimedOut" => true, "pendingRequest" => %{"requestId" => "req"}}} =
               Delegation.wait("p", "task", 1)

      assert messages("message:delegate-request:") == []
    end

    # Found by prop/hal_c2/delegation_wakes_prop_test.exs: a second wait within the
    # millisecond of the first left `expire` a nil change, and the store refused it.
    test "a second wait that gives up on a task gives up as the first did" do
      delegate("running")

      assert {:ok, %{"waitTimedOut" => true}} = Delegation.wait("p", "task", 1)
      assert {:ok, %{"waitTimedOut" => true}} = Delegation.wait("p", "task", 1)
    end

    test "a request that does not end the wait is told once the wait is over" do
      delegate("running")
      open_request("user_input", @at, "message")
      me = self()

      hook_with(fn
        :expiring, "task" ->
          Delegation.request_opened("c", "req")
          send(me, {:during_wait, messages("message:delegate-request:")})

        _stage, _id ->
          :ok
      end)

      assert {:ok, %{"waitTimedOut" => true}} = Delegation.wait("p", "task", 1)
      assert_received {:during_wait, []}
      assert [_] = messages("message:delegate-request:")
    end

    test "a question kept from the caller by its wait is told when the task ended meanwhile" do
      delegate("running")
      open_request("user_input", @at, "message")

      hook_with(fn
        :expiring, "task" ->
          Delegation.request_opened("c", "req")

          {:ok, _} =
            HalC2.Streams.commit("p", :thread, [
              {"subagent", "task", %{"s" => %{"status" => "completed"}}}
            ])

        _stage, _id ->
          :ok
      end)

      assert {:ok, %{"status" => "completed"}} = Delegation.wait("p", "task", 1)
      assert [_] = messages("message:delegate-request:")
    end

    test "a question kept from the caller by its wait is not told for a task cancelled meanwhile" do
      delegate("running")
      open_request("user_input", @at, "message")

      hook_with(fn
        :expiring, "task" ->
          {:ok, _} =
            HalC2.Streams.commit("p", :thread, [
              {"subagent", "task", %{"s" => %{"status" => "cancelled"}}}
            ])

        _stage, _id ->
          :ok
      end)

      assert {:ok, %{"status" => "cancelled"}} = Delegation.wait("p", "task", 1)
      assert messages("message:delegate-request:") == []
    end

    test "asked again under the same id reaches the caller again" do
      delegate("running")
      open_request("user_input")
      Delegation.request_opened("c", "req")
      open_request("user_input", "2026-09-23T10:05:00.000Z")
      Delegation.request_opened("c", "req")

      assert [_, _] = messages("message:delegate-request:")
    end

    test "an approval is the caller's to decide at full access" do
      delegate("running")
      open_request("command")
      Delegation.request_opened("c", "req")

      assert [message] = messages("message:delegate-request:")
      assert message["text"] =~ "rm -rf build\ncleanup"
      assert message["text"] =~ "you run at full access"
      assert message["notification"]["summary"] =~ "waits on an approval"
    end

    test "an approval under a supervised caller is passed on to the user" do
      delegate("running")

      {:ok, _} =
        HalC2.Streams.commit("p", :thread, [thread("p", %{"runtimeMode" => "approval-required"})])

      open_request("command")
      Delegation.request_opened("c", "req")

      assert [message] = messages("message:delegate-request:")
      assert message["text"] =~ "only the user can give"
      refute message["text"] =~ "you run at full access"

      assert {:ok, %{"pendingRequest" => %{"next" => next}}} = Delegation.task_status("p", "task")
      assert next =~ "only the user can give"
    end

    test "is not sent once answered, or for a task that ended" do
      delegate("running")
      open_request("user_input")

      {:ok, _} =
        HalC2.Streams.commit("c", :thread, [
          {"runtime-request", "req", %{"s" => %{"status" => "resolved"}}}
        ])

      Delegation.request_opened("c", "req")
      assert messages("message:delegate-request:") == []

      delegate("completed")
      Delegation.finished("c", "cr", "completed")
      open_request("user_input")
      Delegation.request_opened("c", "req")
      assert messages("message:delegate-request:") == []
    end
  end

  describe "a child left with only a held queue" do
    test "tells its caller once how to resume it, and its task does not end" do
      delegate("failed")

      {:ok, _} =
        HalC2.Streams.commit("c", :thread, [
          run("cr", 1, "failed", %{
            "completedAt" => @at,
            "failure" => %{"message" => "usage limit"}
          }),
          run("q1", 2, "queued", %{"queueHeld" => true}),
          run("q2", 3, "queued", %{"queueHeld" => true})
        ])

      Delegation.finished("c", "cr", "failed")
      Delegation.finished("c", "cr", "failed")

      assert task()["status"] == "running"
      assert [message] = messages("message:delegate-held:")
      assert message["text"] =~ ~s(queued="2")
      assert message["text"] =~ "ended failed: usage limit"
      assert message["text"] =~ "hal_c2_queue_resume (threadId c)"
    end

    # A restart's continuation is a notice too, and goes on with the task itself.
    test "still owes the work a restart's held continuation goes on with" do
      delegate("interrupted")
      id = "message:restart-continuation:cr"
      message = %{"id" => id, "role" => "user", "runId" => "q1", "notification" => %{}}

      {:ok, _} =
        HalC2.Streams.commit("c", :thread, [
          {"message", id, %{"s" => message}},
          run("q1", 2, "queued", %{"queueHeld" => true, "userMessageId" => id})
        ])

      Delegation.finished("c", "cr", "interrupted")
      assert task()["status"] == "running"
      assert [_] = messages("message:delegate-held:")
    end

    test "says why in an adapter's own words when its failure is plain text" do
      delegate("failed")

      {:ok, _} =
        HalC2.Streams.commit("c", :thread, [
          run("cr", 1, "failed", %{"completedAt" => @at, "failure" => "worktree is gone"}),
          run("q1", 2, "queued", %{"queueHeld" => true})
        ])

      Delegation.finished("c", "cr", "failed")

      assert [message] = messages("message:delegate-held:")
      assert message["text"] =~ "ended failed: worktree is gone"
    end

    test "says nothing while a queued run is not held" do
      delegate("completed")

      {:ok, _} =
        HalC2.Streams.commit("c", :thread, [
          run("q1", 2, "queued", %{"queueHeld" => true}),
          run("q2", 3, "queued")
        ])

      Delegation.finished("c", "cr", "completed")
      assert messages("message:delegate-held:") == []
    end
  end

  # hal-c2#4372
  describe "a follow-up to a child whose worktree could not be set up" do
    setup do
      delegate("completed")
      setup = %{"workspacePreparation" => %{"type" => "worktree", "baseRef" => "main"}}

      {:ok, _} =
        HalC2.Streams.commit("c", :thread, [
          run("cr", 1, "failed", Map.put(setup, "completedAt", @at)),
          run("q1", 2, "queued", %{"queueHeld" => true})
        ])

      %{setup: setup}
    end

    test "has its status say nothing starts until the setup is retried" do
      assert {:ok, %{"worktreeMissing" => true, "workState" => "idle", "next" => next}} =
               Delegation.task_status("p", "task")

      assert next =~ "hal_c2_queue_resume"
      assert next =~ "delegate_task"
    end

    test "is only waiting while the setup runs again", %{setup: setup} do
      {:ok, _} = HalC2.Streams.commit("c", :thread, [run("cr", 1, "preparing", setup)])

      assert {:ok, status} = Delegation.task_status("p", "task")
      refute Map.has_key?(status, "worktreeMissing")
    end
  end

  # hal-c2#3188: a child the MC goes on with at its limit's reset is not done yet.
  describe "a child stopped by a usage limit" do
    setup %{tmp_dir: dir} do
      # The settings are files of this test's own.
      home = Application.get_env(:hal_c2, :home)
      Application.put_env(:hal_c2, :home, dir)
      on_exit(fn -> Application.put_env(:hal_c2, :home, home) end)
      start_supervised!(HalC2.Settings)
      delegate("running")
      agent("codex")
      limit("cr")
      # Arming reads whether the caller was put away from its sidebar row.
      for id <- ["p", "c"], do: HalC2.Streams.flush_shell(id)
      :ok
    end

    test "that resumes at the reset reports the resumed run's end, once" do
      settings(%{"autoResumeLimitedThreads" => true})
      Delegation.finished("c", "cr", "failed")

      assert task()["status"] == "running"
      refute woken?()

      resumed("completed")
      Delegation.finished("c", "cr2", "completed")
      Delegation.finished("c", "cr2", "completed")

      assert %{"status" => "completed", "result" => "All done."} = task()
      assert [_one] = messages("message:delegate-result:")
    end

    test "says until when it waits, and a wait for it ends at its own time limit" do
      settings(%{"autoResumeLimitedThreads" => true})
      Delegation.finished("c", "cr", "failed")

      waiting = %{"workState" => "waiting_for_usage_limit", "resumesAt" => @reset}
      assert {:ok, status} = Delegation.task_status("p", "task")
      assert Map.take(status, Map.keys(waiting)) == waiting
      assert status["status"] == "running"

      assert {:ok, %{"waitTimedOut" => true} = waited} = Delegation.wait("p", "task", 1)
      assert Map.take(waited, Map.keys(waiting)) == waiting
      assert task()["status"] == "running"

      resumed("running")
      assert {:ok, %{"workState" => "working"} = status} = Delegation.task_status("p", "task")
      refute Map.has_key?(status, "resumesAt")
    end

    test "that nothing resumes ends its task with the limit" do
      Delegation.finished("c", "cr", "failed")
      ended_by_limit()
    end

    test "whose provider named no reset ends its task with the limit" do
      settings(%{"autoResumeLimitedThreads" => true})
      limit("cr", 1, nil)
      Delegation.finished("c", "cr", "failed")
      ended_by_limit()
    end

    # As a resume the provider rejects at once is: its limit keeps the reset just past.
    test "whose reset had passed when it stopped ends its task with the limit" do
      settings(%{"autoResumeLimitedThreads" => true})
      limit("cr", 1, "2026-09-23T10:00:00.000Z")
      Delegation.finished("c", "cr", "failed")
      ended_by_limit()
    end

    test "that is only snoozed until the reset ends its task with the limit" do
      settings(%{"snoozeLimitedThreads" => true})
      Delegation.finished("c", "cr", "failed")
      ended_by_limit()
    end

    test "that hits the limit again when resumed waits for the new reset, or ends if not resumed" do
      settings(%{"autoResumeLimitedThreads" => true})
      Delegation.finished("c", "cr", "failed")

      later = "2099-01-01T12:00:00.000Z"
      limit("cr2", 2, later)
      Delegation.finished("c", "cr2", "failed")
      assert {:ok, %{"resumesAt" => ^later}} = Delegation.task_status("p", "task")
      refute woken?()

      settings(%{"autoResumeLimitedThreads" => false})
      limit("cr3", 3, "2099-01-01T17:00:00.000Z")
      Delegation.finished("c", "cr3", "failed")
      ended_by_limit()
    end

    for {how, command} <- [
          {"stopped", %{"type" => "run.interrupt"}},
          {"told not to resume",
           %{
             "type" => "thread.metadata.update",
             "limitRecovery" => %{"runId" => "cr", "resetAt" => @reset, "autoResume" => false}
           }},
          {"archived", %{"type" => "thread.archive"}},
          {"deleted", %{"type" => "thread.delete"}},
          {"settled", %{"type" => "thread.settle"}},
          {"switched to another agent",
           %{
             "type" => "thread.model-selection.set",
             "modelSelection" => %{"instanceId" => "claudeAgent", "model" => "m"}
           }}
        ] do
      test "that is #{how} while it waits ends its task with the limit, at once" do
        settings(%{"autoResumeLimitedThreads" => true})
        Delegation.finished("c", "cr", "failed")
        assert task()["status"] == "running"

        assert {:ok, _} =
                 HalC2.Orchestration.dispatch(
                   Map.merge(unquote(Macro.escape(command)), %{
                     "threadId" => "c",
                     "commandId" => "give-up"
                   })
                 )

        await_ended()
        ended_by_limit()
      end
    end

    test "whose recovery choice is cleared with the setting off ends its task" do
      settings(%{"autoResumeLimitedThreads" => true})
      Delegation.finished("c", "cr", "failed")
      settings(%{"autoResumeLimitedThreads" => false})
      assert task()["status"] == "running"

      assert {:ok, _} =
               HalC2.Orchestration.dispatch(%{
                 "type" => "thread.metadata.update",
                 "commandId" => "clear",
                 "threadId" => "c",
                 "limitRecovery" => nil
               })

      await_ended()
      ended_by_limit()
    end

    test "whose resume the MC refuses ends its task with the limit" do
      settings(%{"autoResumeLimitedThreads" => true})
      # Its agent is one this MC no longer has.
      agent("gone")
      Delegation.finished("c", "cr", "failed")
      HalC2.Streams.flush_shell("c")

      {:ok, reset, _} = DateTime.from_iso8601(@reset)

      log =
        capture_log(fn ->
          assert LimitRecovery.sweep(DateTime.to_unix(reset, :millisecond)) == []
        end)

      assert log =~ "limit recovery for c failed"

      await_ended()
      ended_by_limit()
      refute child()["limitRecovery"]["autoResume"]
    end

    test "whose resume is refused as the user chooses to resume again keeps the new one" do
      settings(%{"autoResumeLimitedThreads" => true})
      agent("gone")
      Delegation.finished("c", "cr", "failed")
      HalC2.Streams.flush_shell("c")
      refused = child()["limitRecovery"]["requestId"]

      # The caller's stream is read once the resume was refused, before it is given up.
      meanwhile("p", fn ->
        choose_resume(true)
        true
      end)

      sweep_refused()
      assert %{"autoResume" => true, "requestId" => chosen} = child()["limitRecovery"]
      assert chosen != refused
      assert {:ok, %{"resumesAt" => @reset}} = Delegation.task_status("p", "task")
      refute woken?()

      # The new choice is refused in its turn, and is the one given up.
      HalC2.Streams.flush_shell("c")
      sweep_refused()
      await_ended()
      ended_by_limit()
    end

    # A choice an older MC saved names no request.
    test "whose resume saved without a request is refused ends its task with the limit" do
      settings(%{"autoResumeLimitedThreads" => true})
      agent("gone")
      Delegation.finished("c", "cr", "failed")
      saved = Map.delete(child()["limitRecovery"], "requestId")

      {:ok, _} =
        HalC2.Streams.commit("c", :thread, [
          {"thread", "c", %{"s" => %{"limitRecovery" => saved}}}
        ])

      refute child()["limitRecovery"]["requestId"]
      HalC2.Streams.flush_shell("c")
      sweep_refused()
      await_ended()
      ended_by_limit()
    end

    test "keeps its resume and its task when a stop cut its report off" do
      settings(%{"autoResumeLimitedThreads" => true})
      for id <- ["p", "c"], do: HalC2.Streams.flush_shell(id)
      Recovery.run()
      Recovery.continue()

      assert {:ok, %{"resumesAt" => @reset}} = Delegation.task_status("p", "task")

      # And once more, now that it is armed.
      for id <- ["p", "c"], do: HalC2.Streams.flush_shell(id)
      Recovery.run()
      Recovery.continue()
      assert {:ok, %{"resumesAt" => @reset}} = Delegation.task_status("p", "task")
    end

    test "ends its task at boot when the stop cut off the end of its dropped resume" do
      settings(%{"autoResumeLimitedThreads" => true})
      Delegation.finished("c", "cr", "failed")
      # As the stop committed it, the report that follows lost with the MC.
      HalC2.Orchestration.give_up_resume("c")
      for id <- ["p", "c"], do: HalC2.Streams.flush_shell(id)
      Recovery.run()
      Recovery.continue()
      # Ended before the MC was back, as any end a stop cut off: it wakes nobody.
      assert %{"status" => "failed", "completionDelivery" => %{"state" => "disposed"}} = task()
      refute woken?()
    end

    # As any child that ended just before the stop: the next boot ends its task, and its
    # caller, whose turn is long over, is not woken for it.
    for how <- ["resume was refused", "run failed"] do
      test "whose #{how} just before the MC stopped has its task ended at boot, waking nobody" do
        test = self()

        hook_with(fn
          :reporting, "c" ->
            send(test, {:reporting, self()})
            Process.sleep(:infinity)

          _, _ ->
            :ok
        end)

        case unquote(how) do
          "resume was refused" ->
            settings(%{"autoResumeLimitedThreads" => true})
            agent("gone")
            Delegation.finished("c", "cr", "failed")
            HalC2.Streams.flush_shell("c")
            sweep_refused()

          "run failed" ->
            spawn(fn -> Delegation.report("c", "cr", "failed") end)
        end

        assert_receive {:reporting, reporting}, 5_000
        ref = Process.monitor(reporting)
        Process.exit(reporting, :kill)
        assert_receive {:DOWN, ^ref, _, _, _}, 5_000
        Application.delete_env(:hal_c2, :delegation_hook)
        assert task()["status"] == "running"

        for id <- ["p", "c"], do: HalC2.Streams.flush_shell(id)
        Recovery.run()
        Recovery.continue()
        assert %{"status" => "failed", "completionDelivery" => %{"state" => "disposed"}} = task()
        refute woken?()
      end
    end

    test "loses its resume with its task when the caller cancels it" do
      settings(%{"autoResumeLimitedThreads" => true})
      Delegation.finished("c", "cr", "failed")
      test = self()

      # Given up before the task ends, so no stop between the two leaves it resuming.
      hook_with(fn
        :cancelling, _ -> send(test, {:cancelling, child()["limitRecovery"]["autoResume"]})
        _, _ -> :ok
      end)

      assert {:ok, %{"status" => "cancelled"}} = Delegation.cancel("p", "task")
      assert_received {:cancelling, false}
      assert LimitRecovery.resumes_at(HalC2.Streams.state("c")) == nil
      Delegation.finished("c", "cr", "failed")
      assert task()["status"] == "cancelled"
      refute woken?()
    end

    test "is cancelled, waking nobody, though a check finds its resume given up first" do
      settings(%{"autoResumeLimitedThreads" => true})
      Delegation.finished("c", "cr", "failed")

      meanwhile("p", fn ->
        given_up? = not child()["limitRecovery"]["autoResume"]
        if given_up?, do: Delegation.settle_if_quiet("c")
        given_up?
      end)

      assert {:ok, %{"status" => "cancelled"}} = Delegation.cancel("p", "task")
      assert %{"status" => "cancelled"} = task = task()
      assert task["completionDelivery"]["state"] == "disposed"
      refute Map.has_key?(task, "stopRequestedAt")
      refute woken?()
    end

    test "is cancelled without a word of the queue its limit held" do
      hold_queue()
      settings(%{"autoResumeLimitedThreads" => true})
      Delegation.finished("c", "cr", "failed")

      meanwhile("p", fn ->
        given_up? = not child()["limitRecovery"]["autoResume"]
        if given_up?, do: Delegation.finished("c", "cr", "failed")
        given_up?
      end)

      assert {:ok, %{"status" => "cancelled"}} = Delegation.cancel("p", "task")
      assert messages("message:delegate-") == []
      assert child_runs()["q1"] == "cancelled"
    end

    # News a stop held for the user is no work, so a check finds the child quiet with it.
    test "leaves no held news queued when a check ends its cancelled task" do
      news = %{"id" => "news", "role" => "user", "runId" => "q1", "notification" => %{}}

      {:ok, _} =
        HalC2.Streams.commit("c", :thread, [
          {"message", "news", %{"s" => news}},
          run("q1", 2, "queued", %{"queueHeld" => true, "userMessageId" => "news"})
        ])

      settings(%{"autoResumeLimitedThreads" => true})
      Delegation.finished("c", "cr", "failed")

      meanwhile("p", fn ->
        given_up? = not child()["limitRecovery"]["autoResume"]
        if given_up?, do: Delegation.settle_if_quiet("c")
        given_up?
      end)

      assert {:ok, %{"status" => "cancelled"}} = Delegation.cancel("p", "task")
      assert child_runs()["q1"] == "cancelled"
      refute woken?()
    end

    # The canceller died, or its MC did, between giving the resume up and ending the task.
    for how <- ["the next check", "the next boot"] do
      test "whose cancel was cut off is cancelled by #{how}, waking nobody" do
        settings(%{"autoResumeLimitedThreads" => true})
        Delegation.finished("c", "cr", "failed")

        meanwhile("p", fn ->
          unless child()["limitRecovery"]["autoResume"], do: throw(:cut_off)
        end)

        assert catch_throw(Delegation.cancel("p", "task")) == :cut_off
        assert task()["status"] == "running"

        case unquote(how) do
          "the next check" ->
            Delegation.settle_if_quiet("c")

          "the next boot" ->
            for id <- ["p", "c"], do: HalC2.Streams.flush_shell(id)
            Recovery.run()
            Recovery.continue()
            refute Map.has_key?(task(), "stopRequestedAt")
        end

        assert %{"status" => "cancelled", "completionDelivery" => %{"state" => "disposed"}} =
                 task()

        refute woken?()
      end
    end

    test "keeps the resume of the follow-up that began as its ended task was cancelled" do
      settings(%{"autoResumeLimitedThreads" => true})
      Delegation.finished("c", "cr", "failed")
      later = "2099-01-01T12:00:00.000Z"

      # The canceller read the task open. Before it reads the child, the child resumes and
      # answers, and a follow-up starts in it and stops on a limit of its own.
      meanwhile("c", fn ->
        resumed("completed")
        Delegation.finished("c", "cr2", "completed")
        assert task()["status"] == "completed"
        follow_up_limited(later)
        true
      end)

      assert {:error, "task_not_cancellable", _} = Delegation.cancel("p", "task")
      assert LimitRecovery.resumes_at(HalC2.Streams.state("c")) == later
      assert {:ok, %{"resumesAt" => ^later}} = Delegation.task_status("p", "again")
      assert %{"status" => "completed", "result" => "All done."} = task()
    end

    test "tells its caller of a held queue only when nothing resumes it at the reset" do
      {:ok, _} =
        HalC2.Streams.commit("c", :thread, [run("q1", 2, "queued", %{"queueHeld" => true})])

      settings(%{"autoResumeLimitedThreads" => true})
      Delegation.finished("c", "cr", "failed")
      assert messages("message:delegate-held:") == []
      assert {:ok, %{"resumesAt" => @reset}} = Delegation.task_status("p", "task")

      HalC2.Orchestration.give_up_resume("c")
      Delegation.finished("c", "cr", "failed")
      assert [_one] = messages("message:delegate-held:")
      assert task()["status"] == "running"
    end

    test "tells a caller that was moving of its held queue only once nothing resumes it" do
      hold_queue()
      moving(%{"id" => "move", "label" => "desktop"})
      Delegation.finished("c", "cr", "failed")
      assert task()["heldNoticeOwed"]

      # The user has it resumed before the caller takes messages again.
      choose_resume(true)
      stay()
      Delegation.flush_pending("p")
      assert messages("message:delegate-held:") == []
      assert {:ok, %{"resumesAt" => @reset}} = Delegation.task_status("p", "task")

      choose_resume(false)
      HalC2.Test.Mc.World.await_stream("p", &(held_notices(&1) != []))
      Delegation.flush_pending("p")
      assert [_one] = messages("message:delegate-held:")
      assert task()["status"] == "running"
    end

    test "tells its caller nothing of a held queue at boot while it waits, and once after" do
      hold_queue()
      settings(%{"autoResumeLimitedThreads" => true})
      Delegation.finished("c", "cr", "failed")
      commit_p([run("pr", 1, "completed", %{"completedAt" => @at})])

      stop_and_boot()
      assert messages("message:delegate-") == []
      assert {:ok, %{"resumesAt" => @reset}} = Delegation.task_status("p", "task")

      # As the stop committed it, the report that follows lost with the MC.
      HalC2.Orchestration.give_up_resume("c")
      stop_and_boot()
      stop_and_boot()
      assert [_one] = messages("message:delegate-held:")
      assert task()["status"] == "running"
    end

    test "that resumes while its caller is moving reports the resumed run's end, once" do
      settings(%{"autoResumeLimitedThreads" => true})
      Delegation.finished("c", "cr", "failed")
      moving(%{"id" => "move", "label" => "desktop"})

      resumed("completed")
      Delegation.finished("c", "cr2", "completed")
      assert %{"status" => "completed", "result" => "All done."} = task()
      assert delivery() == "pending"
      refute woken?()

      stay()
      Delegation.flush_pending("p")
      Delegation.flush_pending("p")
      assert delivery() == "delivered"
      assert [%{"text" => text}] = messages("message:delegate-result:")
      assert text =~ "All done."
    end

    # The follow-up `again` runs in the child as cr3, stopped on a limit until `reset`.
    defp follow_up_limited(reset) do
      follow_up = %{
        "id" => "again",
        "origin" => "app_owned",
        "childThreadId" => "c",
        "followUpMessageId" => "again-message",
        "completionWake" => "always",
        "completionDelivery" => %{"state" => "pending", "observedByRunId" => nil},
        "status" => "running",
        "startedAt" => @at
      }

      {:ok, _} = HalC2.Streams.commit("p", :thread, [{"subagent", "again", %{"s" => follow_up}}])

      {:ok, _} =
        HalC2.Streams.commit("c", :thread, [
          {"message", "again-message",
           %{"s" => %{"id" => "again-message", "role" => "user", "runId" => "cr3"}}}
        ])

      limit("cr3", 3, reset)
      Delegation.finished("c", "cr3", "failed")
      assert LimitRecovery.resumes_at(HalC2.Streams.state("c")) == reset
    end

    # A sweep past the reset whose resume the MC refuses.
    defp sweep_refused do
      {:ok, reset, _} = DateTime.from_iso8601(@reset)

      log =
        capture_log(fn ->
          assert LimitRecovery.sweep(DateTime.to_unix(reset, :millisecond)) == []
        end)

      assert log =~ "limit recovery for c failed"
    end

    defp choose_resume(resume) do
      assert {:ok, _} =
               HalC2.Orchestration.dispatch(%{
                 "type" => "thread.metadata.update",
                 "commandId" => "choose-#{resume}",
                 "threadId" => "c",
                 "limitRecovery" => %{
                   "runId" => "cr",
                   "resetAt" => @reset,
                   "autoResume" => resume
                 }
               })
    end

    defp held_notices(state) do
      for {"message:delegate-held:" <> _, message} <- StreamState.get(state, "message"),
          do: message
    end

    defp agent(instance) do
      selection = %{"instanceId" => instance, "model" => "m"}

      {:ok, _} =
        HalC2.Streams.commit("c", :thread, [
          {"thread", "c", %{"s" => %{"modelSelection" => selection}}}
        ])
    end

    defp child, do: StreamState.get(HalC2.Streams.state("c"), "thread")["c"]

    defp await_ended,
      do:
        HalC2.Test.Mc.World.await_stream(
          "p",
          &(StreamState.get(&1, "subagent")["task"]["status"] != "running")
        )

    defp ended_by_limit do
      assert %{"status" => "failed", "result" => result} = task()
      assert result =~ "hit your limit"
      assert [_one] = messages("message:delegate-result:")
      assert LimitRecovery.resumes_at(HalC2.Streams.state("c")) == nil
    end
  end

  # The user's turn hit its limit with the follow-up and a message of the user's behind it.
  describe "a follow-up to a child stopped by a usage limit" do
    setup %{tmp_dir: dir} do
      home = Application.get_env(:hal_c2, :home)
      Application.put_env(:hal_c2, :home, dir)
      on_exit(fn -> Application.put_env(:hal_c2, :home, home) end)
      start_supervised!(HalC2.Settings)
      id = queued_follow_up()
      agent("codex")
      limit("cr2", 2)
      hold(["cr3", "cr4"], true)
      for id <- ["p", "c"], do: HalC2.Streams.flush_shell(id)
      settings(%{"autoResumeLimitedThreads" => true})
      Delegation.finished("c", "cr2", "failed")
      {:ok, id: id}
    end

    test "waits in its queue until the reset, and ends once, with its own run's answer", %{id: id} do
      assert {:ok, status} = Delegation.task_status("p", id)

      assert %{
               "status" => "queued",
               "workState" => "waiting_for_usage_limit",
               "resumesAt" => @reset
             } = status

      assert {:ok, %{"waitTimedOut" => true}} = Delegation.wait("p", id, 1)
      assert messages("message:delegate-") == []

      {:ok, reset, _} = DateTime.from_iso8601(@reset)

      assert %{"type" => "queue.resume"} =
               LimitRecovery.decide("c", DateTime.to_unix(reset, :millisecond))

      hold(["cr3", "cr4"], false)
      {:ok, _} = HalC2.Streams.commit("c", :thread, [run("cr3", 3, "running")])
      Delegation.finished("c", "cr2", "failed")

      assert {:ok, %{"status" => "running", "workState" => "working"}} =
               Delegation.task_status("p", id)

      ended(id, "cr3")
      assert %{"status" => "completed", "result" => "final"} = subagent(id)
    end

    test "is cancelled without the resume of the user's turn before it", %{id: id} do
      assert {:ok, %{"status" => "cancelled"}} = Delegation.cancel("p", id)
      left_to_the_user(id)
    end

    test "is cancelled by the caller's Stop without the resume of the user's turn", %{id: id} do
      assert :ok = Delegation.stop_delegated("p")

      HalC2.Test.Mc.World.await_stream(
        "p",
        &(StreamState.get(&1, "subagent")[id]["completionDelivery"]["state"] == "disposed")
      )

      HalC2.Test.Mc.World.await_stream(
        "c",
        &(StreamState.get(&1, "run")["cr3"]["status"] == "cancelled")
      )

      left_to_the_user(id)
    end

    test "whose message the user removed ends cancelled, once, with the user's turn", %{id: id} do
      for run_id <- ["cr3", "cr4"] do
        assert {:ok, _} =
                 HalC2.Orchestration.dispatch(%{
                   "type" => "queued-run.cancel",
                   "commandId" => "remove-" <> run_id,
                   "threadId" => "c",
                   "runId" => run_id
                 })
      end

      # The user's turn has yet to go on, as when it was running.
      assert :ok = Delegation.settle_if_quiet("c")
      assert %{"status" => "running"} = subagent(id)
      assert LimitRecovery.resumes_at(HalC2.Streams.state("c")) == @reset

      {:ok, _} =
        HalC2.Streams.commit("c", :thread, [run("cr5", 5, "completed", %{"completedAt" => @at})])

      for _ <- 1..2, do: Delegation.finished("c", "cr5", "completed")
      assert %{"status" => "cancelled"} = subagent(id)
      assert length(messages("message:delegate-result:")) <= 1
    end

    # hal-c2#3909: no turn is left to end the task, so giving up the resume does.
    test "whose message the user removed ends cancelled, once, as the user's turn gives up its resume",
         %{id: id} do
      Enum.each(["cr3", "cr4"], &remove/1)
      assert %{"status" => "running"} = subagent(id)
      assert LimitRecovery.resumes_at(HalC2.Streams.state("c")) == @reset

      # The user's Stop of the limited thread.
      stop = %{"type" => "run.interrupt", "threadId" => "c", "commandId" => "stop"}
      assert {:ok, _} = HalC2.Orchestration.dispatch(stop)
      assert LimitRecovery.resumes_at(HalC2.Streams.state("c")) == nil

      HalC2.Test.Mc.World.await_stream(
        "p",
        &(StreamState.get(&1, "subagent")[id]["status"] == "cancelled")
      )

      for _ <- 1..2, do: Delegation.finished("c", "cr2", "failed")
      assert %{"status" => "cancelled"} = subagent(id)
      assert length(messages("message:delegate-result:")) <= 1
    end

    test "tells its caller once when nothing will resume its queue, and stays open", %{id: id} do
      HalC2.Orchestration.give_up_resume("c")
      assert :ok = Delegation.resume_dropped("c")

      HalC2.Test.Mc.World.await_stream("p", fn state ->
        Enum.any?(
          StreamState.list(state, "message"),
          &String.starts_with?(&1["id"], "message:delegate-held:")
        )
      end)

      Delegation.finished("c", "cr2", "failed")
      assert [_one] = messages("message:delegate-held:")
      assert {:ok, %{"status" => "queued"} = status} = Delegation.task_status("p", id)
      refute Map.has_key?(status, "resumesAt")

      assert {:ok, %{"status" => "cancelled"}} = Delegation.cancel("p", id)
      assert messages("message:delegate-result:") == []
    end

    test "whose own run hits the limit waits for that reset, and ends once, resumed", %{id: id} do
      own_run_limited()

      assert {:ok, %{"status" => "running", "resumesAt" => @reset}} =
               Delegation.task_status("p", id)

      ended(id, "cr5")
      assert %{"status" => "completed", "result" => "final"} = subagent(id)
    end

    test "whose own run hit the limit takes its resume with it when cancelled", %{id: id} do
      own_run_limited()
      assert {:ok, %{"status" => "cancelled"}} = Delegation.cancel("p", id)
      assert LimitRecovery.resumes_at(HalC2.Streams.state("c")) == nil
      Delegation.finished("c", "cr3", "failed")
      assert %{"status" => "cancelled"} = subagent(id)
      refute woken?(id)
    end

    defp hold(run_ids, held) do
      {:ok, _} =
        HalC2.Streams.commit(
          "c",
          :thread,
          for(id <- run_ids, do: {"run", id, %{"s" => %{"queueHeld" => held}}})
        )
    end

    # The follow-up's own run started at the reset, and hit the limit in its turn.
    defp own_run_limited do
      {:ok, _} =
        HalC2.Streams.commit("c", :thread, [
          run("cr4", 4, "cancelled", %{"queueHeld" => true, "completedAt" => @at})
        ])

      hold(["cr3"], false)
      limit("cr3", 3)
      Delegation.finished("c", "cr3", "failed")
    end

    # Run `run_id` ended the child's work, its answer "final": the caller hears it once.
    defp ended(id, run_id) do
      {:ok, _} =
        HalC2.Streams.commit("c", :thread, [
          run(run_id, 5, "completed", %{"completedAt" => @at}),
          run("cr4", 4, "cancelled", %{"queueHeld" => true, "completedAt" => @at}),
          {"message", "m2",
           %{"s" => %{"id" => "m2", "runId" => run_id, "role" => "assistant", "text" => "final"}}}
        ])

      for _ <- 1..2, do: Delegation.finished("c", run_id, "completed")
      assert [_one] = messages("message:delegate-result:" <> id)
    end

    # The follow-up is over; the user's turn resumes at its reset, their message behind it.
    defp left_to_the_user(id) do
      assert %{"cr2" => "failed", "cr3" => "cancelled", "cr4" => "queued"} = child_runs()
      assert LimitRecovery.resumes_at(HalC2.Streams.state("c")) == @reset
      Delegation.finished("c", "cr2", "failed")
      assert %{"status" => "cancelled"} = subagent(id)
      assert messages("message:delegate-") == []
    end
  end

  # hal-c2#3909: nothing says yet which turn the message will be in, so the child stops.
  describe "a follow-up cancelled before its message is in" do
    setup %{tmp_dir: dir} do
      home = Application.get_env(:hal_c2, :home)
      Application.put_env(:hal_c2, :home, dir)
      on_exit(fn -> Application.put_env(:hal_c2, :home, home) end)
      start_supervised!(HalC2.Settings)
      finished()
      commit_c([run("cr2", 2, "running", %{"startedAt" => @at})])
      assert {{:ok, _}, id} = follow_up()
      {:ok, id: id}
    end

    test "stops the turn its child works on", %{id: id} do
      assert {:ok, %{"status" => "cancelled"}} = Delegation.cancel("p", id)
      assert interrupt_requested?("cr2")
    end

    test "gives up the resume its child waits for at a usage limit", %{id: id} do
      agent("codex")
      limit("cr2", 2)
      for thread <- ["p", "c"], do: HalC2.Streams.flush_shell(thread)
      settings(%{"autoResumeLimitedThreads" => true})
      :ok = LimitRecovery.arm(HalC2.Streams.state("c"))
      assert LimitRecovery.resumes_at(HalC2.Streams.state("c")) == @reset

      assert {:ok, %{"status" => "cancelled"}} = Delegation.cancel("p", id)
      assert LimitRecovery.resumes_at(HalC2.Streams.state("c")) == nil
      Delegation.finished("c", "cr2", "failed")
      assert %{"status" => "cancelled"} = subagent(id)
      assert messages("message:delegate-") == []
    end
  end

  describe "a delegation without a task" do
    # An agent that names the prompt `prompt` instead of `task` (hal-c2/hal-c2#258) started
    # a child that was sent an empty message and answered that it came through empty.
    test "is refused instead of starting a child with an empty prompt" do
      {:ok, _} =
        HalC2.Streams.commit("p", :thread, [
          thread("p", %{"modelSelection" => %{"instanceId" => "codex", "model" => "m"}}),
          run("pr", 1, "running", %{"providerInstanceId" => "codex"})
        ])

      for input <- [
            %{"prompt" => "look", "title" => "Look"},
            %{"task" => "", "title" => "Look"},
            %{"task" => "  \n", "title" => "Look"}
          ] do
        assert {:error, "invalid_task", message} =
                 Delegation.delegate(%{"id" => "p"}, "codex", input)

        assert message =~ "`task`"
      end

      assert {:error, "Delegated tasks need a `task`" <> _} =
               Delegation.request(%{
                 "parentThreadId" => "p",
                 "parentRunId" => "pr",
                 "task" => nil
               })

      assert StreamState.list(HalC2.Streams.state("p"), "subagent") == []
    end
  end

  describe "a parent with no runtime or interaction mode" do
    test "starts its task instead of looping" do
      {:ok, _} =
        HalC2.Streams.commit("p", :thread, [
          thread("p", %{"modelSelection" => %{"instanceId" => "codex", "model" => "m"}}),
          run("pr", 1, "running", %{"providerInstanceId" => "codex"})
        ])

      assert {:ok, %{"taskId" => _}} =
               Delegation.delegate(%{"id" => "p"}, "codex", %{"task" => "look"})
    end
  end

  describe "a task named by the uuid in its id" do
    # An agent whose context was summarised kept only the uuid of its task ids and was
    # told its live tasks were not found (hal-c2/hal-c2#2612).
    test "is found while its child runs, and can be cancelled" do
      uuid = "f2ac951f-0331-2a30-aa43-d3de51e563f7"
      task_id = "node:subagent:" <> uuid
      delegate("running", %{"id" => task_id})

      assert {:ok, %{"taskId" => ^task_id, "workState" => "working"}} =
               Delegation.task_status("p", uuid, acknowledge: true)

      assert {:ok, %{"taskId" => ^task_id}} = Delegation.task_status("p", task_id)

      assert {:error, "task_not_found", message} = Delegation.task_status("p", "f2ac951f")
      assert message =~ task_id

      assert {:ok, %{"taskId" => ^task_id, "status" => "cancelled"}} =
               Delegation.cancel("p", uuid)

      assert {:error, "task_not_found", "The task was not found for this thread."} =
               Delegation.task_status("p", "f2ac951f")
    end
  end

  defp raw_links(thread_id) do
    thread_id
    |> HalC2.Streams.ensure()
    |> HalC2.Streams.Server.state()
    |> StreamState.get("thread")
    |> Map.get(thread_id)
    |> Links.of()
  end

  defp start_child_run(run_id) do
    {:ok, _} =
      HalC2.Streams.commit("c", :thread, [
        {"run", run_id,
         %{
           "s" => %{
             "id" => run_id,
             "threadId" => "c",
             "ordinal" => 2,
             "status" => "running",
             "createdAt" => @at,
             "updatedAt" => @at
           }
         }}
      ])

    :ok
  end

  describe "a delegated worktree's base ref (hal-c2#2168)" do
    setup %{tmp_dir: dir} do
      prev_home = Application.get_env(:hal_c2, :home)
      Application.put_env(:hal_c2, :home, Path.join(dir, "home"))

      on_exit(fn ->
        if prev_home,
          do: Application.put_env(:hal_c2, :home, prev_home),
          else: Application.delete_env(:hal_c2, :home)
      end)

      start_supervised!(HalC2.Settings)
      start_supervised!(HalC2.Workspace)
      start_supervised!(HalC2.WorktreeSetup)

      repo = Path.join(dir, "repo")
      File.mkdir_p!(repo)
      git = &System.cmd("git", &1, cd: &2, stderr_to_stdout: true)
      commit = ~w(-c user.email=t@t -c user.name=t commit -q --allow-empty -m)

      {_, 0} = git.(~w(init -q -b scaffold/m0), repo)
      {_, 0} = git.(commit ++ ["stale"], repo)
      {stale_sha, 0} = git.(~w(rev-parse HEAD), repo)
      {_, 0} = git.(~w(checkout -q -b main), repo)
      {_, 0} = git.(commit ++ ["current main"], repo)
      {main_sha, 0} = git.(~w(rev-parse HEAD), repo)

      :ok = HalC2.Shell.subscribe(self())

      {:ok, _} =
        HalC2.Projects.mutate(
          %{"type" => "project.create", "projectId" => "proj", "workspaceRoot" => repo},
          trusted: true
        )

      assert_receive {:hal_c2_shell, {:rows, _, [{"proj", _}]}}, HalC2.Test.Wait.ms()

      %{
        repo: repo,
        dir: dir,
        git: git,
        commit: commit,
        stale_sha: String.trim(stale_sha),
        main_sha: String.trim(main_sha)
      }
    end

    defp commit_parent(extra) do
      {:ok, _} =
        HalC2.Streams.commit("p", :thread, [
          thread(
            "p",
            Map.merge(
              %{
                "projectId" => "proj",
                "runtimeMode" => "full-access",
                "interactionMode" => "default",
                "modelSelection" => %{"instanceId" => "codex", "model" => "m"}
              },
              extra
            )
          ),
          run("pr", 1, "running", %{"providerInstanceId" => "codex"})
        ])
    end

    defp await_worktree(child_id, deadline \\ System.monotonic_time(:millisecond) + 10_000) do
      thread =
        child_id
        |> HalC2.Streams.ensure()
        |> HalC2.Streams.Server.state()
        |> StreamState.get("thread")
        |> Map.get(child_id)

      cond do
        is_binary(thread["worktreePath"]) and File.dir?(thread["worktreePath"]) ->
          thread

        System.monotonic_time(:millisecond) < deadline ->
          Process.sleep(25)
          await_worktree(child_id, deadline)

        true ->
          flunk("worktree was never created for #{child_id}: #{inspect(thread)}")
      end
    end

    test "uses the checkout's live branch rather than stale thread.branch", %{
      git: git,
      main_sha: main_sha,
      stale_sha: stale_sha
    } do
      commit_parent(%{"branch" => "scaffold/m0", "worktreePath" => nil})

      assert {:ok, %{"childThreadId" => child_id}} =
               Delegation.delegate(%{"id" => "p"}, "codex", %{
                 "task" => "work",
                 "workspace" => %{"type" => "worktree"}
               })

      child = await_worktree(child_id)
      assert {head, 0} = git.(~w(rev-parse HEAD), child["worktreePath"])
      assert String.trim(head) == main_sha
      refute String.trim(head) == stale_sha

      assert {merge_base, 0} =
               git.(
                 ["config", "--get", "branch.#{child["branch"]}.gh-merge-base"],
                 child["worktreePath"]
               )

      assert String.trim(merge_base) == "main"
    end

    # hal-c2#3146: the checkout's copy of the branch outlives it.
    test "refuses to fetch first from a branch the remote deleted, recording no task", %{
      repo: repo,
      dir: dir,
      git: git
    } do
      remote = Path.join(dir, "origin.git")
      {_, 0} = git.(["init", "-q", "--bare", remote], dir)
      {_, 0} = git.(["remote", "add", "origin", remote], repo)
      {_, 0} = git.(~w(push -q origin main:feature/old main:feature/kept), repo)
      {_, 0} = git.(~w(fetch -q origin), repo)
      {_, 0} = git.(~w(update-ref -d refs/heads/feature/old), remote)
      commit_parent(%{"branch" => "main", "worktreePath" => nil})

      # Counts what the remote is asked.
      [asked, stub] = for name <- ~w(asked git-asks), do: Path.join(dir, name)
      File.write!(asked, "")

      File.write!(stub, """
      #!/bin/sh
      case "$*" in *"ls-remote "*) echo asked >> #{HalC2.Test.Shell.sh(asked)};; esac
      exec git "$@"
      """)

      File.chmod!(stub, 0o755)
      Application.put_env(:hal_c2, :git_command, stub)
      on_exit(fn -> Application.delete_env(:hal_c2, :git_command) end)

      workspace = &%{"type" => "worktree", "baseRef" => &1, "startFromOrigin" => true}
      gone = ~s("origin/feature/old", a branch the remote "origin" has deleted.)

      assert {:error, "workspace_invalid", message} =
               Delegation.delegate(%{"id" => "p"}, "codex", %{
                 "task" => "work",
                 "workspace" => workspace.("feature/old")
               })

      assert message =~ gone

      assert {:error, message} =
               Delegation.request(%{
                 "parentThreadId" => "p",
                 "parentRunId" => "pr",
                 "task" => "work",
                 "workspace" => workspace.("origin/feature/old")
               })

      assert message =~ gone
      assert StreamState.list(HalC2.Streams.state("p"), "subagent") == []

      # One that goes ahead asks once, not again as its thread is launched.
      File.write!(asked, "")

      assert {:ok, %{"childThreadId" => child_id}} =
               Delegation.delegate(%{"id" => "p"}, "codex", %{
                 "task" => "work",
                 "workspace" => workspace.("feature/kept")
               })

      assert await_worktree(child_id)
      assert File.read!(asked) == "asked\n"
    end

    test "uses detached HEAD rather than stale thread.branch", %{
      repo: repo,
      git: git,
      commit: commit,
      stale_sha: stale_sha
    } do
      {_, 0} = git.(~w(checkout -q --detach HEAD), repo)
      {_, 0} = git.(commit ++ ["detached tip"], repo)
      {detached_sha, 0} = git.(~w(rev-parse HEAD), repo)
      detached_sha = String.trim(detached_sha)

      commit_parent(%{"branch" => "scaffold/m0", "worktreePath" => nil})

      assert {:ok, %{"childThreadId" => child_id}} =
               Delegation.delegate(%{"id" => "p"}, "codex", %{
                 "task" => "work",
                 "workspace" => %{"type" => "worktree"}
               })

      child = await_worktree(child_id)
      assert {head, 0} = git.(~w(rev-parse HEAD), child["worktreePath"])
      assert String.trim(head) == detached_sha
      refute String.trim(head) == stale_sha
    end

    test "uses the live branch of a caller worktree whose branch switched", %{
      repo: repo,
      dir: dir,
      git: git,
      commit: commit
    } do
      wt = Path.join(dir, "caller-wt")
      {_, 0} = git.(["worktree", "add", "-q", "-b", "live-branch", wt, "main"], repo)
      {_, 0} = git.(commit ++ ["live worktree commit"], wt)
      {live_sha, 0} = git.(~w(rev-parse HEAD), wt)
      live_sha = String.trim(live_sha)

      commit_parent(%{"branch" => "scaffold/m0", "worktreePath" => wt})

      assert {:ok, %{"childThreadId" => child_id}} =
               Delegation.delegate(%{"id" => "p"}, "codex", %{
                 "task" => "work",
                 "workspace" => %{"type" => "worktree"}
               })

      child = await_worktree(child_id)
      assert {head, 0} = git.(~w(rev-parse HEAD), child["worktreePath"])
      assert String.trim(head) == live_sha

      assert {merge_base, 0} =
               git.(
                 ["config", "--get", "branch.#{child["branch"]}.gh-merge-base"],
                 child["worktreePath"]
               )

      assert String.trim(merge_base) == "live-branch"

      assert {:ok, %{"childThreadId" => inherited_id}} =
               Delegation.delegate(%{"id" => "p"}, "codex", %{
                 "task" => "inspect",
                 "workspace" => %{"type" => "inherit"}
               })

      inherited =
        inherited_id
        |> HalC2.Streams.ensure()
        |> HalC2.Streams.Server.state()
        |> StreamState.get("thread")
        |> Map.get(inherited_id)

      assert inherited["worktreePath"] == wt
      assert inherited["branch"] == "live-branch"

      # The clients are told where each works: at once where that is the caller's.
      assert checkout_of(inherited_id) == %{"worktreePath" => wt, "branch" => "live-branch"}
      assert await_checkout(child_id) == Map.take(child, ~w(worktreePath branch))
    end

    test "is told to the caller when it is there, follows its branch, and stays with an ended task" do
      commit_parent(%{"branch" => "main", "worktreePath" => nil})

      assert {:ok, %{"childThreadId" => child_id}} =
               Delegation.delegate(%{"id" => "p"}, "codex", %{
                 "task" => "work",
                 "workspace" => %{"type" => "worktree"}
               })

      child = await_worktree(child_id)
      path = child["worktreePath"]
      await_checkout(child_id)
      works_in = &dispatch_checkout(child_id, &1, &2)
      works_in.(path, "renamed")
      assert checkout_of(child_id) == %{"worktreePath" => path, "branch" => "renamed"}

      # A stop before the caller heard: the next start tells it.
      task = task_of(child_id)

      {:ok, _} =
        HalC2.Streams.commit("p", :thread, [{"subagent", task["id"], %{"u" => ["checkout"]}}])

      assert checkout_of(child_id) == nil
      Delegation.reconcile("p")
      assert checkout_of(child_id) == %{"worktreePath" => path, "branch" => "renamed"}

      # Its worktree is no more than gone; it does not work in the project's checkout.
      works_in.(nil, "renamed")
      assert checkout_of(child_id) == nil
      works_in.(path, "renamed")

      ended = %{"s" => %{"status" => "completed"}}
      {:ok, _} = HalC2.Streams.commit("p", :thread, [{"subagent", task["id"], ended}])
      works_in.(nil, nil)
      assert checkout_of(child_id) == %{"worktreePath" => path, "branch" => "renamed"}
    end

    defp dispatch_checkout(child_id, path, branch) do
      {:ok, _} =
        HalC2.Orchestration.dispatch(%{
          "type" => "thread.metadata.update",
          "threadId" => child_id,
          "worktreePath" => path,
          "branch" => branch
        })
    end

    defp checkout_of(child_id), do: task_of(child_id)["checkout"]

    # The setup tells the caller after the thread has its worktree.
    defp await_checkout(child_id) do
      :ok = HalC2.Streams.subscribe("p", self(), nil)
      await_told(child_id)
    end

    defp await_told(child_id) do
      with nil <- checkout_of(child_id) do
        assert_receive {:hal_c2_stream, "p", _}, HalC2.Test.Wait.ms()
        await_told(child_id)
      end
    end

    defp task_of(child_id) do
      "p"
      |> HalC2.Streams.state()
      |> StreamState.list("subagent")
      |> Enum.find(&(&1["childThreadId"] == child_id))
    end
  end

  # hal-c2#2612: a caller whose context was compacted kept its tasks' ids without their
  # `node:subagent:` prefix, or only the worker's thread, while the worker's run had
  # ended with a command still running.
  describe "a task named by its caller" do
    @task_id "node:subagent:f2ac951f-0331-2a30-aa43-d3de51e563f7"

    setup do
      task = %{
        "id" => @task_id,
        "origin" => "app_owned",
        "childThreadId" => "c",
        "completionWake" => "always",
        "completionDelivery" => %{"state" => "pending", "observedByRunId" => nil},
        "status" => "running",
        "runId" => "pr",
        "startedAt" => @at
      }

      native = %{
        "id" => "node:subagent:claude:toolu_1",
        "origin" => "provider_native",
        "childThreadId" => "n",
        "status" => "running"
      }

      {:ok, _} =
        HalC2.Streams.commit("p", :thread, [
          thread("p"),
          run("pr", 1, "running"),
          {"subagent", @task_id, %{"s" => task}},
          {"node", @task_id,
           %{"s" => %{"id" => @task_id, "kind" => "subagent", "status" => "running"}}},
          {"subagent", native["id"], %{"s" => native}}
        ])

      {:ok, _} =
        HalC2.Streams.commit("q", :thread, [
          thread("q"),
          {"subagent", "node:subagent:other",
           %{"s" => %{task | "id" => "node:subagent:other", "childThreadId" => "d"}}}
        ])

      # The worker's turn ended and left a command running.
      {:ok, _} =
        HalC2.Streams.commit("c", :thread, [
          thread("c", %{
            "lineage" => %{"relationshipToParent" => "subagent", "parentThreadId" => "p"}
          }),
          run("cr", 1, "completed", %{"completedAt" => @at}),
          {"turn-item", "turn-item:cmd",
           %{
             "s" => %{
               "id" => "turn-item:cmd",
               "runId" => "cr",
               "ordinal" => 1,
               "type" => "command_execution",
               "status" => "running"
             }
           }}
        ])

      :ok
    end

    test "is found by its id, its bare id or its worker's thread" do
      for ref <- [@task_id, "f2ac951f-0331-2a30-aa43-d3de51e563f7", "c"] do
        assert Delegation.task_id("p", ref) == @task_id

        assert {:ok, %{"taskId" => @task_id, "workState" => "waiting_for_children"}} =
                 Delegation.task_status("p", ref)
      end
    end

    test "is not another thread's, nor a provider's own subagent" do
      for ref <- ["d", "other", "n", "claude:toolu_1", "node:subagent:none"] do
        assert Delegation.task_id("p", ref) == ref
        assert {:error, "task_not_found", _} = Delegation.task_status("p", ref)
      end
    end
  end

  # Its Codex conversation is archived as its idle session is unloaded.
  describe "a finished child nobody is expected back at" do
    @first "2026-09-23T09:59:59.999Z"

    # The child's one message is its task, sent by the caller.
    defp laid_aside(delivery \\ %{"state" => "delivered"}, status \\ "completed") do
      delegate("completed", %{"status" => status, "completionDelivery" => delivery})
      child_thread(%{"lastVisitedAt" => @first})
      message("c", "m-task", %{"senderThreadId" => "p"})
    end

    defp child_thread(fields), do: change("c", "thread", "c", fields)

    defp change(stream, kind, id, fields) do
      {:ok, _} = HalC2.Streams.commit(stream, :thread, [{kind, id, %{"s" => fields}}])
      :ok
    end

    defp message(stream, id, fields) do
      whole =
        Map.merge(%{"id" => id, "role" => "user", "text" => "x", "createdAt" => @at}, fields)

      change(stream, "message", id, whole)
    end

    # Another thread under or beside the child, as the sidebar knows it.
    defp another(id, fields) do
      {:ok, _} = HalC2.Streams.commit(id, :thread, [thread(id, fields)])
      :ok = HalC2.Streams.flush_shell(id)
    end

    test "is laid aside once its result is with the caller" do
      laid_aside()
      assert Delegation.laid_aside?("c")

      change("p", "subagent", "task", %{"completionDelivery" => %{"state" => "acknowledged"}})
      assert Delegation.laid_aside?("c")
    end

    test "is not while its result is owed, promised, or waits in the caller's queue" do
      laid_aside(%{"state" => "pending"})
      refute Delegation.laid_aside?("c")

      promised = %{"state" => "acknowledged", "promised" => true}
      change("p", "subagent", "task", %{"completionDelivery" => promised})
      refute Delegation.laid_aside?("c")

      change("p", "subagent", "task", %{"completionDelivery" => %{"state" => "delivered"}})
      message("p", "m-result", %{"delegatedCompletion" => %{"taskIds" => ["task"]}})
      {:ok, _} = HalC2.Streams.commit("p", :thread, [run("wake", 2, "queued")])
      change("p", "run", "wake", %{"userMessageId" => "m-result"})
      refute Delegation.laid_aside?("c")

      change("p", "run", "wake", %{"status" => "running"})
      assert Delegation.laid_aside?("c")
    end

    test "is not unless every task it was given completed" do
      for status <- ~w(failed interrupted cancelled running) do
        laid_aside(%{"state" => "delivered"}, status)
        refute Delegation.laid_aside?("c"), status
      end

      laid_aside()
      second = %{"id" => "two", "origin" => "app_owned", "childThreadId" => "c"}
      change("p", "subagent", "two", Map.put(second, "status", "running"))
      refute Delegation.laid_aside?("c")
    end

    test "is not while a turn of its own runs" do
      laid_aside()
      {:ok, _} = HalC2.Streams.commit("c", :thread, [run("cr2", 2, "running")])
      refute Delegation.laid_aside?("c")
    end

    test "is not once the user opened, pinned, wrote in or forked it" do
      laid_aside()
      child_thread(%{"lastVisitedAt" => "2026-09-23T10:05:00.000Z"})
      refute Delegation.laid_aside?("c")

      child_thread(%{"lastVisitedAt" => @first, "pinnedAt" => @at})
      refute Delegation.laid_aside?("c")

      child_thread(%{"pinnedAt" => nil})
      assert Delegation.laid_aside?("c")

      another("fork", %{"forkedFrom" => %{"type" => "run", "threadId" => "c", "runId" => "cr"}})
      refute Delegation.laid_aside?("c")

      another("fork", %{"forkedFrom" => %{"type" => "run", "threadId" => "x", "runId" => "r"}})
      assert Delegation.laid_aside?("c")

      message("c", "m-user", %{})
      refute Delegation.laid_aside?("c")
    end

    # Codex archives the threads a conversation spawned along with it.
    test "is not once the user opened a subagent of its own" do
      laid_aside()

      native = %{
        "forkedFrom" => %{"type" => "node", "threadId" => "x"},
        "lineage" => %{"relationshipToParent" => "subagent", "parentThreadId" => "c"}
      }

      another("n", native)
      assert Delegation.laid_aside?("c")
      another("n", Map.put(native, "lastVisitedAt", @at))
      refute Delegation.laid_aside?("c")
    end

    test "is never a thread the user started, or one that is gone" do
      delegate("completed")
      refute Delegation.laid_aside?("p")
      refute Delegation.laid_aside?("nowhere")
    end
  end

  # Upstream #34877: the child's id was its parent's and the task's together, so each
  # delegation carried the whole of the one above it and a chain of them grew past the
  # 100 characters an agent could cite.
  describe "the id a subagent thread is given" do
    test "is a short, fixed-length one of its own, whatever its caller's id is" do
      delegate("running")

      assert {:error, _} =
               Delegation.request(%{
                 "parentThreadId" => "p",
                 "parentRunId" => "pr",
                 "task" => "x",
                 "modelSelection" => %{"instanceId" => "ghost", "model" => "m"}
               })

      assert [%{"childThreadId" => child}] =
               "p"
               |> HalC2.Streams.ensure()
               |> HalC2.Streams.Server.state()
               |> StreamState.list("subagent")
               |> Enum.reject(&(&1["id"] == "task"))

      assert child =~ ~r/^thread:subagent:[0-9a-f]{16}$/
    end
  end

  # Upstream #36529: a queue held for the user left the task reading as working, though
  # `held_queue/1` had already told the caller that nothing would start it again.
  describe "a task whose child is left with only a queue held for the user" do
    # A message someone wrote the child, waiting behind its ended turn.
    defp follow_up_queued(extra) do
      {:ok, _} =
        HalC2.Streams.commit("c", :thread, [
          {"message", "hm",
           %{"s" => %{"id" => "hm", "role" => "user", "text" => "and check the docs"}}},
          run("cr2", 2, "queued", Map.merge(%{"userMessageId" => "hm"}, extra))
        ])

      :ok
    end

    test "reads as idle: only the user starts it again" do
      delegate("completed")
      answered("m1", "cr", "First pass done.")
      follow_up_queued(%{"queueHeld" => true})

      assert %{"status" => "running"} = task()
      assert {:ok, %{"workState" => "idle"}} = Delegation.task_status("p", "task")
    end

    test "reads as working while the queue is the child's own to start" do
      delegate("completed")
      answered("m1", "cr", "First pass done.")
      follow_up_queued(%{})

      assert {:ok, %{"workState" => "working"}} = Delegation.task_status("p", "task")
    end
  end
end
