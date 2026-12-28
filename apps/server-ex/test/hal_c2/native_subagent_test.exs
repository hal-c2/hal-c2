defmodule HalC2.Orchestration.NativeSubagentTest do
  # The stream-level settle for an end no runtime reports (a deleted thread):
  # the still-running work in its provider subagents' child threads ends too. And
  # what plugins that hear turns hear of a subagent's work as it ends.
  use ExUnit.Case, async: false

  alias HalC2.Orchestration.{NativeSubagent, TurnWriter}
  alias HalC2.StreamState

  @moduletag :tmp_dir
  @at "2026-09-23T10:00:00.000Z"

  setup %{tmp_dir: dir} do
    start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
    start_supervised!(HalC2.Streams)
    :ok
  end

  test "a tool call still running when its subagent ends is heard once, ended, as the parent turn's" do
    start_supervised!({Registry, keys: :unique, name: HalC2.Plugins.Hooks})

    {:ok, _} =
      Registry.register(HalC2.Plugins.Hooks, {:observe, "listener"}, %{
        id: "listener",
        dropped: :counters.new(1, [])
      })

    {:ok, _} = HalC2.Streams.commit("p", :thread, [{"thread", "p", %{"s" => %{"id" => "p"}}}])

    ids = %{
      thread: "p",
      run: "r1",
      root_node: "node:root:r1",
      provider_thread: "pt",
      driver: "claudeAgent"
    }

    sub = NativeSubagent.start(ids, "agent-1", %{"prompt" => "Schedule it"})
    assert_received {:observe, %{"itemType" => "subagent"}}

    sub =
      NativeSubagent.item(sub, "tool-1", "dynamic_tool", "running", %{
        "providerToolName" => "CronCreate"
      })

    refute_received {:observe, %{"tool" => "CronCreate"}}

    NativeSubagent.finish(sub, "interrupted", nil)

    assert_received {:observe,
                     %{
                       "type" => "turn.item",
                       "tool" => "CronCreate",
                       "status" => "interrupted",
                       "threadId" => "p",
                       "runId" => "r1",
                       "subagent" => true
                     }}

    refute_received {:observe, %{"tool" => "CronCreate"}}
  end

  test "a subagent's call is heard with its parent thread's project, though its handle predates the project and run" do
    start_supervised!({Registry, keys: :unique, name: HalC2.Plugins.Hooks})

    {:ok, _} =
      Registry.register(HalC2.Plugins.Hooks, {:observe, "listener"}, %{
        id: "listener",
        dropped: :counters.new(1, [])
      })

    {:ok, _} =
      HalC2.Streams.commit("p", :thread, [
        {"thread", "p", %{"s" => %{"id" => "p", "projectId" => "proj"}}}
      ])

    ids = %{
      thread: "p",
      run: "r1",
      root_node: "node:root:r1",
      provider_thread: "pt",
      driver: "claudeAgent"
    }

    # The handle as an MC from before kept it, carried over by an upgrade in place.
    sub =
      NativeSubagent.start(ids, "agent-1", %{"prompt" => "Schedule it"})
      |> Map.drop([:run, :project])

    NativeSubagent.item(sub, "tool-1", "dynamic_tool", "completed", %{
      "providerToolName" => "CronCreate"
    })

    assert_received {:observe,
                     %{
                       "tool" => "CronCreate",
                       "threadId" => "p",
                       "runId" => nil,
                       "projectId" => "proj",
                       "subagent" => true
                     }}
  end

  test "a call its subagent's end cut short is not heard again when the provider reports its end late" do
    start_supervised!({Registry, keys: :unique, name: HalC2.Plugins.Hooks})

    {:ok, _} =
      Registry.register(HalC2.Plugins.Hooks, {:observe, "listener"}, %{
        id: "listener",
        dropped: :counters.new(1, [])
      })

    {:ok, _} = HalC2.Streams.commit("p", :thread, [{"thread", "p", %{"s" => %{"id" => "p"}}}])

    ids = %{
      thread: "p",
      run: "r1",
      root_node: "node:root:r1",
      provider_thread: "pt",
      driver: "codex"
    }

    sub = NativeSubagent.start(ids, "agent-1", %{"prompt" => "Schedule it"})
    tool = %{"providerToolName" => "CronCreate"}
    sub = NativeSubagent.item(sub, "tool-1", "dynamic_tool", "running", tool)
    NativeSubagent.finish(sub, "interrupted", nil)
    assert_received {:observe, %{"tool" => "CronCreate", "status" => "interrupted"}}

    # Codex keeps the finished subagent and still routes the call's completion to it.
    NativeSubagent.item(sub, "tool-1", "dynamic_tool", "completed", tool)
    NativeSubagent.item(sub, "tool-1", "dynamic_tool", "completed", tool)
    refute_received {:observe, %{"tool" => "CronCreate"}}
  end

  test "settle_children ends a child thread's running work and leaves finished work" do
    {:ok, _} =
      HalC2.Streams.commit("p", :thread, [
        {"thread", "p", %{"s" => %{"id" => "p", "title" => "p"}}},
        {"subagent", "sub",
         %{
           "s" => %{
             "id" => "sub",
             "origin" => "provider_native",
             "childThreadId" => "c",
             "status" => "cancelled"
           }
         }},
        {"subagent", "task",
         %{
           "s" => %{
             "id" => "task",
             "origin" => "app_owned",
             "childThreadId" => "other",
             "status" => "running"
           }
         }}
      ])

    {:ok, _} =
      HalC2.Streams.commit("c", :thread, [
        {"thread", "c", %{"s" => %{"id" => "c", "title" => "c"}}},
        {"turn-item", "turn-item:codex:cmd-1",
         %{
           "s" => %{
             "id" => "turn-item:codex:cmd-1",
             "type" => "command_execution",
             "status" => "running",
             "streaming" => true,
             "createdAt" => @at
           }
         }},
        {"turn-item", "turn-item:codex:done-1",
         %{
           "s" => %{
             "id" => "turn-item:codex:done-1",
             "type" => "command_execution",
             "status" => "completed",
             "createdAt" => @at
           }
         }}
      ])

    assert :ok = NativeSubagent.settle_children("p", "cancelled")

    items =
      "c"
      |> HalC2.Streams.ensure()
      |> HalC2.Streams.Server.state()
      |> StreamState.get("turn-item")

    assert items["turn-item:codex:cmd-1"]["status"] == "cancelled"
    assert items["turn-item:codex:cmd-1"]["streaming"] == false
    assert items["turn-item:codex:done-1"]["status"] == "completed"
  end

  # A Claude workflow's agents are subagents of the subagent that runs it.
  test "a subagent's own subagents end with it, but for those its runtime ends itself" do
    {:ok, _} = HalC2.Streams.commit("p", :thread, [{"thread", "p", %{"s" => %{"id" => "p"}}}])
    ids = %{thread: "p", run: "r1", root_node: "node:root:r1", driver: "claudeAgent"}
    flow = NativeSubagent.start(Map.put(ids, :provider_thread, nil), "flow", %{"title" => "f"})
    inner = %{ids | thread: flow.child, run: nil, root_node: flow.root}

    [left, kept] =
      for name <- ["left", "kept"] do
        sub =
          NativeSubagent.start(Map.put(inner, :provider_thread, nil), name, %{"title" => name})

        NativeSubagent.item(sub, "call-#{name}", "command_execution", "running", %{
          "input" => "ls"
        })
      end

    NativeSubagent.finish(flow, "cancelled", nil, running: [kept])

    status = fn sub ->
      command =
        sub.child
        |> HalC2.Streams.state()
        |> StreamState.list("turn-item")
        |> Enum.find(&(&1["type"] == "command_execution"))

      item = StreamState.fetch(HalC2.Streams.state(flow.child), "turn-item", sub.item)
      entity = StreamState.fetch(HalC2.Streams.state(flow.child), "subagent", sub.id)
      {entity["status"], item["status"], command["status"]}
    end

    assert status.(left) == {"cancelled", "cancelled", "cancelled"}
    assert status.(kept) == {"running", "running", "running"}

    NativeSubagent.finish(kept, "completed", "Done")
    assert {"completed", "completed", _} = status.(kept)
  end

  # Review of #1398: a runtime that went leaves a try at its run's end to end the work it
  # kept running, of its run and its instance's earlier runs (`TurnWriter.abandon/5`'s
  # `lost:`). Before that try, the next run's runtime resumed a subagent an earlier
  # run started (Claude's SendMessage), and the try ended it under that runtime.
  test "a lost runtime's end leaves the subagent a later run resumed running" do
    resumed_subagent(%{1 => "completed", 2 => "failed", 3 => "running"}, "run-1", "run-3")

    # The lost runtime drove run 2, whose end already recorded.
    assert :ok = TurnWriter.abandon("p", "run-2", "failed", "gone", lost: true)

    assert_running("run-1")
  end

  # Review of #1398: the try of the run that started the subagent took it by the run it
  # was recorded under, as did the work its runtime had ended, which an end the store
  # refused keeps for the tries after it (`TurnWatch.ending/2`).
  for ended? <- [false, true] do
    test "the lost end of the run that started a subagent leaves it to the run that resumed it (ended: #{ended?})" do
      resumed_subagent(%{1 => "failed", 2 => "running"}, "run-1", "run-2")
      ended = if unquote(ended?), do: [ended: NativeSubagent.keys("sub")], else: []

      assert :ok = TurnWriter.abandon("p", "run-1", "failed", "gone", [lost: true] ++ ended)

      assert_running("run-1")
    end
  end

  # Review of #1398 (Copilot): the end read the thread of every provider subagent the
  # thread ever had before it asked which run drives it, and again on each try the
  # store refused. Subagents of earlier runs are none of its business, and their
  # threads stay closed.
  for opts <- [[], [lost: true], [ended: [{"node", "other"}]]] do
    test "the end of a run leaves the threads of earlier runs' subagents unread (#{inspect(opts)})" do
      subagent(%{1 => "completed", 2 => "running"}, "run-1")

      stale = %{
        "id" => "turn-item:claudeAgent:cmd-1",
        "type" => "command_execution",
        "status" => "running",
        "createdAt" => @at
      }

      {:ok, _} = HalC2.Streams.commit("c", :thread, [{"turn-item", stale["id"], %{"s" => stale}}])
      HalC2.Streams.stop("c")
      refute open?("c")

      assert :ok = TurnWriter.abandon("p", "run-2", "failed", "gone", unquote(opts))

      refute open?("c")

      assert %{"status" => "completed"} =
               StreamState.get(HalC2.Streams.state("p"), "subagent")["sub"]

      assert %{"status" => "running"} =
               StreamState.get(HalC2.Streams.state("c"), "turn-item")[stale["id"]]
    end
  end

  # #1465: the store refused the resume, and took the work the subagent then did in its own
  # thread. The end of the run that started it, held until the store took it, still had it
  # as its own and ended that work under the runtime that drove it.
  test "a subagent whose resume the store dropped leaves nothing for the end of an earlier run" do
    subagent(%{1 => "failed", 2 => "running"}, "run-1")

    HalC2.Streams.unrecorded("p", fn ->
      resume("run-2")
      # To the runtime that resumed it, it runs.
      assert_running("run-1")
    end)

    ended = NativeSubagent.keys("sub")
    assert :ok = TurnWriter.abandon("p", "run-1", "failed", "gone", lost: true, ended: ended)

    # Nothing of the resume is recorded, in either thread, so nothing reads as running.
    test = self()
    spawn_link(fn -> send(test, {:recorded, recorded()}) end)
    assert_receive {:recorded, {"completed", nil}}

    # The runtime that resumed it still has it running until its turn is over.
    HalC2.Streams.unrecorded("p", fn -> assert_running("run-1") end)
    HalC2.Streams.forget_unrecorded()

    # The next turn's work in the subagent's thread is recorded again.
    resume("run-2")
    assert_running("run-1")
  end

  # And an end of the run that resumed it ends it as that run's, whatever run started it.
  test "the end of the run that resumed a subagent ends it" do
    resumed_subagent(%{1 => "failed", 2 => "running"}, "run-1", "run-2")

    assert :ok = TurnWriter.abandon("p", "run-2", "failed", "gone")

    parent = HalC2.Streams.state("p")
    assert %{"status" => "failed"} = StreamState.get(parent, "subagent")["sub"]
    assert %{"status" => "failed"} = StreamState.get(parent, "node")["sub"]

    assert %{"status" => "failed"} =
             StreamState.get(parent, "turn-item")["turn-item:subagent:sub"]

    assert %{"status" => "failed"} =
             StreamState.get(HalC2.Streams.state("c"), "turn-item")["turn-item:claudeAgent:cmd-1"]
  end

  # A Codex subagent's progress is the command it runs now, which goes with it; Claude's
  # sums up the work, all that is left of a subagent that ended without an answer.
  for {driver, left} <- [{"codex", nil}, {"claudeAgent", "mix test"}] do
    test "what a #{driver} subagent was doing, once its run ends under it" do
      run = %{"id" => "r1", "threadId" => "p", "status" => "running", "ordinal" => 1}

      {:ok, _} =
        HalC2.Streams.commit("p", :thread, [
          {"thread", "p", %{"s" => %{"id" => "p", "title" => "p"}}},
          {"run", "r1", %{"s" => run}}
        ])

      ids = %{
        thread: "p",
        run: "r1",
        root_node: "node:root:r1",
        provider_thread: "pt",
        driver: unquote(driver)
      }

      sub = NativeSubagent.start(ids, "agent-1", %{"prompt" => "Run the tests"})
      NativeSubagent.progress(sub, "mix test")
      assert progress(sub) == [{"running", "mix test"}, {"running", "mix test"}]

      assert :ok = TurnWriter.abandon("p", "r1", "failed", "gone")
      assert progress(sub) == [{"failed", unquote(left)}, {"failed", unquote(left)}]
    end
  end

  test "a pasted secret in what a subagent does now stays out of the thread" do
    ids = %{
      thread: "p",
      run: "r1",
      root_node: "node:root:r1",
      provider_thread: "pt",
      driver: "codex"
    }

    sub = NativeSubagent.start(ids, "agent-1", %{"prompt" => "Pair the phone"})
    script = ~s|node -e 'request_secret({pastedSecret: "pair-7421"})'|

    for opts <- [[], [thinking: true]] do
      NativeSubagent.progress(sub, script, opts)
      assert [{_, shown}, {_, shown}] = progress(sub)
      assert shown =~ "request_secret"

      for id <- ["p", sub.child],
          do: refute(inspect(HalC2.Streams.state(id), limit: :infinity) =~ "pair-7421")
    end
  end

  # Review of #1398 (Copilot): the try read which run drives the subagent, then settled
  # the work in its thread in a transaction of its own. The run that resumed it, and
  # the command it started in its thread, landed between the two, and the try failed
  # that command while the subagent ran on. The resume lands at the `n`th time the try
  # reaches the subagent's thread (or after it, if it does not reach it that often).
  for ended? <- [false, true], n <- [1, 2] do
    test "a lost end leaves the command a run that resumes the subagent meanwhile starts (ended: #{ended?}, at #{n})" do
      subagent(%{1 => "failed", 2 => "running"}, "run-1")
      test = self()
      HalC2.Test.Env.put_app(:streams_hook, {__MODULE__, :resume_at, [test, unquote(n)]})
      ended = if unquote(ended?), do: [ended: NativeSubagent.keys("sub")], else: []

      assert :ok = TurnWriter.abandon("p", "run-1", "failed", "gone", [lost: true] ++ ended)
      Application.delete_env(:hal_c2, :streams_hook)
      unless Process.get(:resumed), do: resume("run-2")

      assert_running("run-1")
    end
  end

  @doc false
  # The `n`th time the test's process reaches the subagent's thread, the run that
  # resumes it does, once.
  def resume_at(test, n, :ensured, "c") do
    count = Process.get(:reached, 0) + 1
    Process.put(:reached, count)

    if self() == test and count == n and not Process.get(:resumed, false) do
      Process.put(:resumed, true)
      resume("run-2")
    end

    :ok
  end

  def resume_at(_test, _n, _stage, _stream), do: :ok

  # Thread "p" with runs of `statuses` by ordinal, and a provider subagent run `origin`
  # started and ended, which run `resumer` resumed: it runs a command in its thread "c".
  describe "what a provider reports of a subagent once it has run" do
    setup do
      selection = %{
        "instanceId" => "claudeAgent",
        "model" => "claude-opus-5-5",
        "options" => [%{"id" => "effort", "value" => "high"}, %{"id" => "fast", "value" => true}]
      }

      {:ok, _} =
        HalC2.Streams.commit("p", :thread, [
          {"thread", "p", %{"s" => %{"id" => "p", "modelSelection" => selection}}}
        ])

      ids = %{
        thread: "p",
        run: "r1",
        root_node: "node:root:r1",
        provider_thread: "pt",
        driver: "claudeAgent"
      }

      {:ok, ids: ids}
    end

    test "is its effort only then, its other options its parent's", %{ids: ids} do
      sub = NativeSubagent.start(ids, "agent-1", %{"prompt" => "Go", "effort" => nil})
      assert {"claude-opus-5-5", %{"fast" => true}} = ran_on(sub)

      NativeSubagent.reported(sub, %{"effort" => "low"}, &(&1 != "claude-opus-5-5"))
      assert {_, %{"fast" => true} = options} = ran_on(sub)
      refute is_map_key(options, "effort")

      NativeSubagent.reported(sub, %{"effort" => "low"}, &(&1 == "claude-opus-5-5"))
      assert {"claude-opus-5-5", %{"fast" => true, "effort" => "low"}} = ran_on(sub)
    end

    test "is its launch's when that named one", %{ids: ids} do
      sub = NativeSubagent.start(ids, "agent-1", %{"prompt" => "Go", "effort" => "max"})
      assert {_, %{"effort" => "max"}} = ran_on(sub)
      # A provider that says nothing of effort leaves the parent's.
      sub = NativeSubagent.start(ids, "agent-2", %{"prompt" => "Go"})
      assert {_, %{"effort" => "high"}} = ran_on(sub)
    end

    test "is its model, which one its launch named stays before", %{ids: ids} do
      task = %{"prompt" => "Go", "effort" => nil}
      sub = NativeSubagent.start(ids, "agent-1", task)
      NativeSubagent.reported(sub, %{"model" => "claude-haiku-4-5"})
      assert {"claude-haiku-4-5", options} = ran_on(sub)
      refute is_map_key(options, "effort")
      assert recorded_model(sub) == "claude-haiku-4-5"

      sub = NativeSubagent.start(ids, "agent-2", Map.put(task, "model", "claude-sonnet-4-6"))
      NativeSubagent.reported(sub, %{"model" => "claude-haiku-4-5"})
      assert recorded_model(sub) == "claude-sonnet-4-6"
    end

    test "is its model alone, the effort Codex named with its start kept", %{ids: ids} do
      task = %{"prompt" => "Go", "reasoningEffort" => "low"}
      sub = NativeSubagent.start(%{ids | driver: "codex"}, "spawn-1", task)
      NativeSubagent.reported(sub, %{"model" => "gpt-5.5"})
      assert {"gpt-5.5", %{"reasoningEffort" => "low"}} = ran_on(sub)
    end
  end

  defp ran_on(sub) do
    thread = StreamState.get(HalC2.Streams.state(sub.child), "thread")[sub.child]
    selection = thread["modelSelection"]
    {selection["model"], Map.new(selection["options"] || [], &{&1["id"], &1["value"]})}
  end

  defp recorded_model(sub),
    do: StreamState.get(HalC2.Streams.state("p"), "subagent")[sub.id]["model"]

  defp resumed_subagent(statuses, origin, resumer) do
    subagent(statuses, origin)
    resume(resumer)
  end

  # Thread "p" with runs of `statuses` by ordinal, and a provider subagent run `origin`
  # started and ended, with its thread "c".
  defp subagent(statuses, origin) do
    run = fn ordinal, status ->
      id = "run-#{ordinal}"

      {"run", id,
       %{
         "s" => %{
           "id" => id,
           "threadId" => "p",
           "status" => status,
           "ordinal" => ordinal,
           "providerInstanceId" => "claudeAgent",
           "rootNodeId" => "node-root-#{ordinal}"
         }
       }}
    end

    done = %{"runId" => origin, "status" => "completed", "completedAt" => @at}

    {:ok, _} =
      HalC2.Streams.commit(
        "p",
        :thread,
        [{"thread", "p", %{"s" => %{"id" => "p", "title" => "p"}}}] ++
          Enum.map(statuses, fn {ordinal, status} -> run.(ordinal, status) end) ++
          [
            {"subagent", "sub",
             %{
               "s" =>
                 Map.merge(done, %{
                   "id" => "sub",
                   "threadId" => "p",
                   "origin" => "provider_native",
                   "childThreadId" => "c",
                   "nativeTaskRef" => %{"nativeId" => "task-1"}
                 })
             }},
            {"node", "sub", %{"s" => Map.put(done, "id", "sub")}},
            {"turn-item", "turn-item:subagent:sub",
             %{
               "s" =>
                 Map.merge(done, %{
                   "id" => "turn-item:subagent:sub",
                   "type" => "subagent",
                   "nodeId" => "sub"
                 })
             }}
          ]
      )

    {:ok, _} =
      HalC2.Streams.commit("c", :thread, [
        {"thread", "c", %{"s" => %{"id" => "c", "title" => "c"}}}
      ])
  end

  # Run `resumer` resumes the subagent, and it runs a command in its thread.
  defp resume(resumer) do
    entity = StreamState.get(HalC2.Streams.state("p"), "subagent")["sub"]
    ids = %{thread: "p", run: resumer, driver: "claudeAgent", instance: "claudeAgent"}
    NativeSubagent.resume(ids, entity, "go on")

    command = %{
      "id" => "turn-item:claudeAgent:cmd-1",
      "type" => "command_execution",
      "status" => "running",
      "createdAt" => @at
    }

    {:ok, _} =
      HalC2.Streams.commit("c", :thread, [{"turn-item", command["id"], %{"s" => command}}])
  end

  # The status and progress of a subagent and of its row.
  defp progress(sub) do
    for {kind, id} <- [{"subagent", sub.id}, {"turn-item", sub.item}] do
      entity = StreamState.get(HalC2.Streams.state("p"), kind)[id]
      {entity["status"], entity["progress"]}
    end
  end

  # Whether stream `id`'s server runs: the registry forgets one a moment after it stops.
  defp open?(id),
    do: Enum.any?(Registry.lookup(HalC2.Streams.Registry, id), &Process.alive?(elem(&1, 0)))

  # How the record has the subagent and the command in its thread.
  defp recorded do
    command =
      StreamState.get(HalC2.Streams.state("c"), "turn-item")["turn-item:claudeAgent:cmd-1"]

    {StreamState.get(HalC2.Streams.state("p"), "subagent")["sub"]["status"], command["status"]}
  end

  # The subagent, its node and item, and the command in its thread all still run.
  defp assert_running(origin) do
    parent = HalC2.Streams.state("p")

    assert %{"status" => "running", "runId" => ^origin} =
             StreamState.get(parent, "subagent")["sub"]

    assert %{"status" => "running"} = StreamState.get(parent, "node")["sub"]

    assert %{"status" => "running"} =
             StreamState.get(parent, "turn-item")["turn-item:subagent:sub"]

    assert %{"status" => "running"} =
             StreamState.get(HalC2.Streams.state("c"), "turn-item")["turn-item:claudeAgent:cmd-1"]
  end
end
