defmodule HalC2.Orchestration.RecoveryTest do
  use ExUnit.Case, async: false

  alias HalC2.Orchestration.Recovery
  alias HalC2.StreamState

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
    start_supervised!(HalC2.Streams)
    start_supervised!(HalC2.Shell)
    :ok
  end

  test "a turn left running when the MC stopped is settled at boot" do
    :ok = HalC2.Shell.subscribe(self())
    at = "2026-09-23T10:00:00.000Z"

    {:ok, _} =
      HalC2.Streams.commit("t1", :thread, [
        {"thread", "t1",
         %{"s" => %{"id" => "t1", "title" => "Busy", "createdAt" => at, "updatedAt" => at}}},
        {"run", "r1",
         %{"s" => %{"id" => "r1", "ordinal" => 1, "status" => "running", "requestedAt" => at}}},
        {"run", "r2",
         %{"s" => %{"id" => "r2", "ordinal" => 2, "status" => "queued", "queuePosition" => 1}}},
        {"run-attempt", "a1", %{"s" => %{"id" => "a1", "status" => "running"}}},
        {"node", "n1", %{"s" => %{"id" => "n1", "status" => "waiting"}}},
        {"turn-item", "i1",
         %{"s" => %{"id" => "i1", "status" => "running", "streaming" => true, "ordinal" => 0}}},
        {"message", "m1", %{"s" => %{"id" => "m1", "streaming" => true}}},
        {"runtime-request", "q1", %{"s" => %{"id" => "q1", "status" => "pending"}}},
        {"provider-thread", "p1", %{"s" => %{"id" => "p1", "status" => "active"}}}
      ])

    assert_receive {:hal_c2_shell, {:rows, _, [{"t1", {"thread", %{"activeRunId" => "r1"}}}]}},
                   1_000

    assert Recovery.run() == ["t1"]
    state = HalC2.Streams.Server.state(HalC2.Streams.ensure("t1"))

    assert %{"status" => "interrupted", "completedAt" => _} = StreamState.get(state, "run")["r1"]
    assert %{"status" => "interrupted"} = StreamState.get(state, "run-attempt")["a1"]
    # A queued message stays queued, held until the user resumes the queue.
    assert %{"status" => "queued", "queueHeld" => true} = StreamState.get(state, "run")["r2"]
    assert %{"status" => "interrupted"} = StreamState.get(state, "node")["n1"]

    assert %{"status" => "interrupted", "streaming" => false} =
             StreamState.get(state, "turn-item")["i1"]

    assert %{"streaming" => false} = StreamState.get(state, "message")["m1"]

    assert %{"status" => "expired", "responseCapability" => %{"type" => "not_resumable"}} =
             StreamState.get(state, "runtime-request")["q1"]

    assert %{"status" => "idle"} = StreamState.get(state, "provider-thread")["p1"]

    # Settled threads are left alone.
    assert Recovery.settle("t1") == {0, nil}
  end

  # hal-c2#4060: no provider was asked anything for a run still waiting for its workspace.
  # One that was running may have been read.
  test "a run cut off before its agent was asked says so, and a running one does not" do
    for {id, status} <- [{"waiting", "preparing"}, {"working", "running"}] do
      {:ok, _} =
        HalC2.Streams.commit(id, :thread, [
          {"thread", id, %{"s" => %{"id" => id, "title" => id}}},
          {"run", "r1", %{"s" => %{"id" => "r1", "ordinal" => 1, "status" => status}}}
        ])

      :ok = HalC2.Streams.flush_shell(id)
    end

    assert Enum.sort(Recovery.run()) == ["waiting", "working"]

    assert [{"interrupted", true}, {"interrupted", nil}] =
             for(
               id <- ["waiting", "working"],
               run = StreamState.get(HalC2.Streams.state(id), "run")["r1"],
               do: {run["status"], run["unsent"]}
             )
  end

  # The boot ends a cut-off run, so its `completedAt` counts the time the MC was down.
  test "a cut-off run keeps when it was last seen working" do
    {:ok, _} =
      HalC2.Streams.commit("t4", :thread, [
        {"thread", "t4", %{"s" => %{"id" => "t4", "title" => "Cut"}}},
        {"run", "r1",
         %{
           "s" => %{
             "id" => "r1",
             "ordinal" => 1,
             "status" => "running",
             "activeAttemptId" => "a1",
             "requestedAt" => "2026-09-23T10:00:00.000Z",
             "startedAt" => "2026-09-23T10:00:01.000Z"
           }
         }},
        {"run-attempt", "a1",
         %{
           "s" => %{
             "id" => "a1",
             "status" => "running",
             "updatedAt" => "2026-09-23T10:00:02.000Z"
           }
         }},
        {"turn-item", "done",
         %{
           "s" => %{
             "id" => "done",
             "runId" => "r1",
             "status" => "completed",
             "ordinal" => 0,
             "updatedAt" => "2026-09-23T10:00:40.000Z"
           }
         }},
        {"turn-item", "busy",
         %{
           "s" => %{
             "id" => "busy",
             "runId" => "r1",
             "status" => "running",
             "ordinal" => 1,
             "updatedAt" => "2026-09-23T10:01:30.000Z"
           }
         }},
        {"turn-item", "other",
         %{
           "s" => %{
             "id" => "other",
             "runId" => "r0",
             "status" => "completed",
             "ordinal" => 2,
             "updatedAt" => "2026-09-23T11:00:00.000Z"
           }
         }}
      ])

    assert {_, nil} = Recovery.settle("t4")
    run = StreamState.get(HalC2.Streams.state("t4"), "run")["r1"]
    assert run["status"] == "interrupted"
    assert run["lastActivityAt"] == "2026-09-23T10:01:30.000Z"
    assert run["completedAt"] != run["lastActivityAt"]
  end

  # An MC from before recovery settled runs could leave a message streaming, or a steer
  # on it, in a run that has since gone to disk with the thread's older runs.
  test "a message left streaming in an older run on disk is settled too" do
    previous = Application.get_env(:hal_c2, :stream_hot_items)
    Application.put_env(:hal_c2, :stream_hot_items, 2)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:hal_c2, :stream_hot_items, previous),
        else: Application.delete_env(:hal_c2, :stream_hot_items)
    end)

    {:ok, _} =
      HalC2.Streams.commit("t9", :thread, [
        {"thread", "t9", %{"s" => %{"id" => "t9", "title" => "Long"}}}
      ])

    for i <- 1..6 do
      run = "r#{i}"
      message = %{"id" => "#{run}-m", "runId" => run, "text" => "q#{i}"}

      message =
        case i do
          1 -> Map.merge(message, %{"streaming" => false, "steerWaiting" => true})
          # Saved by an MC from before `steerWaiting`.
          2 -> Map.put(message, "steer", "waiting")
          3 -> Map.put(message, "streaming", true)
          _ -> message
        end

      {:ok, _} =
        HalC2.Streams.commit("t9", :thread, [
          {"run", run, %{"s" => %{"id" => run, "ordinal" => i, "status" => "completed"}}},
          {"message", "#{run}-m", %{"s" => message}}
          | for(
              j <- 1..3,
              do: {"turn-item", "#{run}-i#{j}", %{"s" => %{"runId" => run, "text" => "#{j}"}}}
            )
        ])
    end

    state = HalC2.Streams.state("t9")
    assert state.floor != nil
    for i <- 1..3, do: assert(StreamState.get(state, "message")["r#{i}-m"] == nil)

    assert {3, nil} = Recovery.settle("t9")
    waiting = StreamState.fetch(HalC2.Streams.state("t9"), "message", "r1-m")
    assert waiting["text"] == "q1" and not Map.has_key?(waiting, "steerWaiting")
    saved = StreamState.fetch(HalC2.Streams.state("t9"), "message", "r2-m")
    assert saved["text"] == "q2" and not Map.has_key?(saved, "steer")
    assert StreamState.fetch(HalC2.Streams.state("t9"), "message", "r3-m")["streaming"] == false
  end

  # A held run that a newer message passed is numbered above the run that passed it.
  test "a turn that passed a held queue can still be continued after the restart" do
    at = "2026-09-23T10:00:00.000Z"

    {:ok, _} =
      HalC2.Streams.commit("t3", :thread, [
        {"thread", "t3",
         %{"s" => %{"id" => "t3", "title" => "Passed", "createdAt" => at, "updatedAt" => at}}},
        {"run", "stop",
         %{"s" => %{"id" => "stop", "ordinal" => 1, "status" => "failed", "completedAt" => at}}},
        {"run", "passed",
         %{
           "s" => %{
             "id" => "passed",
             "ordinal" => 2,
             "status" => "running",
             "providerThreadId" => "p1"
           }
         }},
        {"run", "held",
         %{
           "s" => %{
             "id" => "held",
             "ordinal" => 3,
             "status" => "queued",
             "queuePosition" => 1,
             "queueHeld" => true
           }
         }},
        {"provider-thread", "p1",
         %{"s" => %{"id" => "p1", "status" => "active", "nativeThreadRef" => %{"id" => "n1"}}}}
      ])

    assert {_, %{"id" => "passed"}} = Recovery.settle("t3")
  end

  test "background work left running after its turn is ended at boot" do
    :ok = HalC2.Shell.subscribe(self())
    at = "2026-09-23T10:00:00.000Z"

    {:ok, _} =
      HalC2.Streams.commit("t2", :thread, [
        {"thread", "t2",
         %{"s" => %{"id" => "t2", "title" => "Quiet", "createdAt" => at, "updatedAt" => at}}},
        {"run", "r1",
         %{"s" => %{"id" => "r1", "ordinal" => 1, "status" => "completed", "completedAt" => at}}},
        {"subagent", "s1",
         %{"s" => %{"id" => "s1", "origin" => "provider_native", "status" => "running"}}},
        {"turn-item", "i1",
         %{
           "s" => %{
             "id" => "i1",
             "type" => "subagent",
             "runId" => "r1",
             "status" => "running",
             "ordinal" => 0,
             "nativeItemRef" => %{"nativeId" => "agent-1"}
           }
         }}
      ])

    assert_receive {:hal_c2_shell,
                    {:rows, _, [{"t2", {"thread", %{"runningBackgroundTasks" => [_]}}}]}},
                   1_000

    assert Recovery.run() == ["t2"]
    state = HalC2.Streams.Server.state(HalC2.Streams.ensure("t2"))
    assert %{"status" => "interrupted"} = StreamState.get(state, "subagent")["s1"]
    assert %{"status" => "interrupted"} = StreamState.get(state, "turn-item")["i1"]
    assert %{"status" => "completed"} = StreamState.get(state, "run")["r1"]
    assert {"thread", %{"runningBackgroundTasks" => []}} = HalC2.Shell.row(node(), "t2")
  end

  # Review of #1398: a subagent the last turn resumed is that turn's background work,
  # though an earlier run started it (`NativeSubagent.run/1`).
  # Upstream #23648: nothing wakes the thread once the process that would have is gone.
  test "a wakeup the agent scheduled for itself is gone at boot" do
    waiting =
      HalC2.Projection.BackgroundWork.put_wakeup(%{"id" => "p1", "status" => "idle"}, true)

    {:ok, _} =
      HalC2.Streams.commit("t1", :thread, [
        {"thread", "t1", %{"s" => %{"id" => "t1", "title" => "Waiting"}}},
        {"run", "r1", %{"s" => %{"id" => "r1", "ordinal" => 1, "status" => "completed"}}},
        {"provider-thread", "p1", %{"s" => waiting}}
      ])

    :ok = HalC2.Streams.flush_shell("t1")
    Recovery.run()

    state = HalC2.Streams.Server.state(HalC2.Streams.ensure("t1"))
    assert %{"pendingBackgroundTasks" => []} = StreamState.get(state, "provider-thread")["p1"]
  end

  test "the note at boot names a subagent the last turn resumed" do
    :ok = HalC2.Shell.subscribe(self())
    at = "2026-09-23T10:00:00.000Z"
    run = &%{"s" => %{"id" => &1, "ordinal" => &2, "status" => "completed", "completedAt" => at}}
    open = %{"runId" => "r1", "status" => "running"}

    {:ok, _} =
      HalC2.Streams.commit("t2", :thread, [
        {"thread", "t2",
         %{"s" => %{"id" => "t2", "title" => "Quiet", "createdAt" => at, "updatedAt" => at}}},
        {"run", "r1", run.("r1", 1)},
        {"run", "r2", run.("r2", 2)},
        {"subagent", "s1",
         %{
           "s" =>
             Map.merge(open, %{
               "id" => "s1",
               "origin" => "provider_native",
               "resumedRunId" => "r2"
             })
         }},
        {"turn-item", "turn-item:subagent:s1",
         %{
           "s" =>
             Map.merge(open, %{
               "id" => "turn-item:subagent:s1",
               "type" => "subagent",
               "nodeId" => "s1",
               "title" => "Review the diff",
               "ordinal" => 0
             })
         }}
      ])

    assert_receive {:hal_c2_shell,
                    {:rows, _, [{"t2", {"thread", %{"runningBackgroundTasks" => [_]}}}]}},
                   1_000

    assert Recovery.run() == ["t2"]
    state = HalC2.Streams.Server.state(HalC2.Streams.ensure("t2"))
    assert StreamState.get(state, "thread")["t2"]["restartNote"] =~ "Review the diff"
  end

  test "ending a dead process's work between boots tells the next turn what ended" do
    at = "2026-09-23T10:00:00.000Z"

    {:ok, _} =
      HalC2.Streams.commit("t4", :thread, [
        {"thread", "t4",
         %{"s" => %{"id" => "t4", "title" => "Child", "createdAt" => at, "updatedAt" => at}}},
        {"run", "r1",
         %{"s" => %{"id" => "r1", "ordinal" => 1, "status" => "completed", "completedAt" => at}}},
        {"turn-item", "i1",
         %{
           "s" => %{
             "id" => "i1",
             "runId" => "r1",
             "type" => "command_execution",
             "input" => "npm run dev",
             "status" => "running",
             "ordinal" => 0
           }
         }}
      ])

    assert Recovery.end_orphaned_work("t4") == 1
    state = HalC2.Streams.Server.state(HalC2.Streams.ensure("t4"))
    assert StreamState.get(state, "turn-item")["i1"]["status"] == "interrupted"
    assert StreamState.get(state, "thread")["t4"]["restartNote"] =~ "npm run dev"
    assert Recovery.end_orphaned_work("t4") == 0
  end

  # What a Codex subagent runs now goes with it; Claude's progress sums up its work.
  test "a dead process's Codex subagent no longer shows the command it ran" do
    at = "2026-09-23T10:00:00.000Z"

    subagent = fn driver ->
      {"turn-item", driver,
       %{
         "s" => %{
           "id" => driver,
           "runId" => "r1",
           "type" => "subagent",
           "origin" => "provider_native",
           "driver" => driver,
           "progress" => "mix test",
           "status" => "running",
           "ordinal" => 0
         }
       }}
    end

    {:ok, _} =
      HalC2.Streams.commit("t5", :thread, [
        {"thread", "t5",
         %{"s" => %{"id" => "t5", "title" => "Child", "createdAt" => at, "updatedAt" => at}}},
        {"run", "r1",
         %{"s" => %{"id" => "r1", "ordinal" => 1, "status" => "completed", "completedAt" => at}}},
        subagent.("codex"),
        subagent.("claudeAgent")
      ])

    assert Recovery.end_orphaned_work("t5") == 2
    rows = StreamState.get(HalC2.Streams.Server.state(HalC2.Streams.ensure("t5")), "turn-item")
    assert %{"codex" => codex, "claudeAgent" => %{"progress" => "mix test"}} = rows
    assert codex["status"] == "interrupted"
    refute is_map_key(codex, "progress")
  end

  test "a delegated task is left running at boot, as it settles with its own thread" do
    :ok = HalC2.Shell.subscribe(self())
    at = "2026-09-23T10:00:00.000Z"

    {:ok, _} =
      HalC2.Streams.commit("t3", :thread, [
        {"thread", "t3",
         %{"s" => %{"id" => "t3", "title" => "Parent", "createdAt" => at, "updatedAt" => at}}},
        {"run", "r1",
         %{"s" => %{"id" => "r1", "ordinal" => 1, "status" => "completed", "completedAt" => at}}},
        {"subagent", "s1",
         %{"s" => %{"id" => "s1", "origin" => "app_owned", "status" => "running"}}},
        {"node", "s1", %{"s" => %{"id" => "s1", "kind" => "subagent", "status" => "running"}}},
        {"turn-item", "i1",
         %{
           "s" => %{
             "id" => "i1",
             "type" => "subagent",
             "runId" => "r1",
             "nodeId" => "s1",
             "status" => "running",
             "ordinal" => 0
           }
         }}
      ])

    assert_receive {:hal_c2_shell,
                    {:rows, _, [{"t3", {"thread", %{"runningBackgroundTasks" => [_]}}}]}},
                   1_000

    assert Recovery.run() == []
    state = HalC2.Streams.Server.state(HalC2.Streams.ensure("t3"))
    assert %{"status" => "running"} = StreamState.get(state, "subagent")["s1"]
    assert %{"status" => "running"} = StreamState.get(state, "node")["s1"]
    assert %{"status" => "running"} = StreamState.get(state, "turn-item")["i1"]
  end

  # Before a message the user writes closed them, a question asked in the background
  # stayed open after the user moved on. The boot closes those the user wrote after.
  test "a question the user wrote over before it closed is closed at boot" do
    :ok = HalC2.Shell.subscribe(self())
    at = "2026-09-23T10:00:00.000Z"
    message = %{"type" => "message"}

    question = fn id, asked ->
      [
        {"runtime-request", id,
         %{
           "s" => %{
             "id" => id,
             "status" => "pending",
             "kind" => "user-input",
             "nodeId" => "node:" <> id,
             "createdAt" => asked,
             "responseCapability" => message
           }
         }},
        {"turn-item", "turn-item:" <> id,
         %{
           "s" => %{
             "id" => "turn-item:" <> id,
             "type" => "user_input_request",
             "requestId" => id,
             "status" => "waiting",
             "ordinal" => 0
           }
         }}
      ]
    end

    written = fn id, written, fields ->
      {"message", id,
       %{
         "s" =>
           Map.merge(
             %{
               "id" => id,
               "role" => "user",
               "text" => id,
               "createdAt" => written,
               "createdBy" => "user"
             },
             fields
           )
       }}
    end

    {:ok, _} =
      HalC2.Streams.commit(
        "t5",
        :thread,
        [
          {"thread", "t5",
           %{"s" => %{"id" => "t5", "title" => "Asked", "createdAt" => at, "updatedAt" => at}}},
          {"run", "r1",
           %{
             "s" => %{
               "id" => "r1",
               "ordinal" => 1,
               "status" => "completed",
               "startedAt" => at,
               "completedAt" => at
             }
           }},
          # m1 was queued as r0 and promoted into r1's running turn.
          {"run", "r0",
           %{
             "s" => %{
               "id" => "r0",
               "ordinal" => 2,
               "status" => "cancelled",
               "userMessageId" => "m1",
               "startedAt" => nil
             }
           }}
        ] ++
          question.("q1", "2026-09-23T10:00:01.000Z") ++
          question.("q9", "2026-09-23T10:00:00.500Z") ++
          question.("q0", "2026-09-23T10:00:02.000Z") ++
          [
            # q0 was asked in the millisecond the user wrote, but before; q9 loses its
            # seq below, as one from before the stream's v1 migration has none.
            written.("m1", "2026-09-23T10:00:02.000Z", %{"runId" => "r1"})
          ] ++
          question.("q2", "2026-09-23T10:00:03.000Z") ++
          [
            # Neither another thread's agent nor the MC writes as the user.
            written.("m2", "2026-09-23T10:00:04.000Z", %{
              "createdBy" => "agent",
              "senderThreadId" => "t9"
            }),
            written.("m3", "2026-09-23T10:00:05.000Z", %{"usageLimitContinuationOfRunId" => "r1"}),
            # Nor does one the agent never got: its run failed before its provider took it.
            written.("m4", "2026-09-23T10:00:06.000Z", %{"runId" => "r2"}),
            {"run", "r2",
             %{
               "s" => %{
                 "id" => "r2",
                 "ordinal" => 3,
                 "status" => "failed",
                 "userMessageId" => "m4",
                 "startedAt" => nil
               }
             }}
          ]
      )

    assert_receive {:hal_c2_shell,
                    {:rows, _, [{"t5", {"thread", %{"pendingRuntimeRequest" => %{}}}}]}},
                   1_000

    :sys.replace_state(HalC2.Streams.ensure("t5"), fn server ->
      update_in(server.stream.created, &Map.delete(&1, {"runtime-request", "q9"}))
    end)

    assert Recovery.run() == []
    state = HalC2.Streams.Server.state(HalC2.Streams.ensure("t5"))

    assert %{"status" => "cancelled", "closedBy" => "message"} =
             StreamState.get(state, "runtime-request")["q1"]

    assert %{"status" => "cancelled", "closedBy" => "message"} =
             StreamState.get(state, "runtime-request")["q9"]

    assert %{"status" => "cancelled"} = StreamState.get(state, "turn-item")["turn-item:q1"]

    assert %{"status" => "cancelled", "closedBy" => "message"} =
             StreamState.get(state, "runtime-request")["q0"]

    # Asked after the user last wrote, so still the question the thread asks.
    assert %{"status" => "pending"} = StreamState.get(state, "runtime-request")["q2"]
    assert %{"status" => "waiting"} = StreamState.get(state, "turn-item")["turn-item:q2"]

    assert {"thread", %{"pendingRuntimeRequest" => %{"id" => "q2"}}} =
             HalC2.Shell.row(node(), "t5")
  end

  # A run of messages the user did not write (delegated results, say) can push the one
  # the user wrote out of memory.
  test "a question the user wrote over is closed at boot when that message has gone cold" do
    previous = Application.get_env(:hal_c2, :stream_hot_items)
    Application.put_env(:hal_c2, :stream_hot_items, 1)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:hal_c2, :stream_hot_items, previous),
        else: Application.delete_env(:hal_c2, :stream_hot_items)
    end)

    :ok = HalC2.Shell.subscribe(self())
    at = "2026-09-23T10:00:00.000Z"

    {:ok, _} =
      HalC2.Streams.commit("t6", :thread, [
        {"thread", "t6",
         %{"s" => %{"id" => "t6", "title" => "Cold", "createdAt" => at, "updatedAt" => at}}},
        {"runtime-request", "q1",
         %{
           "s" => %{
             "id" => "q1",
             "status" => "pending",
             "kind" => "user-input",
             "createdAt" => "2026-09-23T10:00:01.000Z",
             "responseCapability" => %{"type" => "message"}
           }
         }}
      ])

    for i <- 1..6 do
      run = "r#{i}"
      written = "2026-09-23T10:00:#{10 + i}.000Z"

      # The user wrote the first; another thread's agent the rest.
      fields =
        if i == 1,
          do: %{"createdBy" => "user"},
          else: %{"createdBy" => "agent", "senderThreadId" => "t9"}

      {:ok, _} =
        HalC2.Streams.commit("t6", :thread, [
          {"run", run,
           %{"s" => %{"id" => run, "ordinal" => i, "status" => "running", "startedAt" => written}}},
          {"message", "m#{i}",
           %{
             "s" =>
               Map.merge(
                 %{"id" => "m#{i}", "runId" => run, "role" => "user", "text" => "m#{i}"},
                 Map.put(fields, "createdAt", written)
               )
           }}
          | for(
              j <- 1..3,
              do:
                {"turn-item", "#{run}-i#{j}",
                 %{"s" => %{"id" => "#{run}-i#{j}", "runId" => run, "ordinal" => 10 * i + j}}}
            )
        ])

      {:ok, _} =
        HalC2.Streams.commit("t6", :thread, [
          {"run", run, %{"s" => %{"status" => "completed", "completedAt" => written}}}
        ])
    end

    state = HalC2.Streams.Server.state(HalC2.Streams.ensure("t6"))
    refute Map.has_key?(StreamState.get(state, "message"), "m1")
    assert %{"createdBy" => "user"} = StreamState.fetch(state, "message", "m1")

    assert_receive {:hal_c2_shell,
                    {:rows, _, [{"t6", {"thread", %{"pendingRuntimeRequest" => %{}}}}]}},
                   1_000

    Recovery.run()
    state = HalC2.Streams.Server.state(HalC2.Streams.ensure("t6"))

    assert %{"status" => "cancelled", "closedBy" => "message"} =
             StreamState.get(state, "runtime-request")["q1"]
  end
end
