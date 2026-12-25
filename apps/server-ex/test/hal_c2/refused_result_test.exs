defmodule HalC2.RefusedResultTest do
  # What a thread's agent could not take reaches it once it can, with nobody sending the
  # thread a message first (hal-c2#3759).
  use ExUnit.Case, async: false

  alias HalC2.Orchestration.Delegation
  alias HalC2.StreamState
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  @moduletag :tmp_dir
  @at "2026-09-23T10:00:00.000Z"

  setup %{tmp_dir: dir} do
    context =
      %{mc: Mc.start(dir), clients: %{}, projects: %{}, threads: %{}}
      |> World.create_project("demo")
      |> then(&World.put_client(&1, World.client(&1)))

    Mc.ensure(HalC2.Orchestration.OwedResults)
    File.mkdir_p!(Path.join(context.mc.home, "gate"))

    context =
      context
      |> World.agents()
      |> World.providers()
      |> World.create_thread("parent")
      |> World.create_thread("child")

    {:ok, context: context}
  end

  test "a result that came while its caller's provider was off starts a turn once it is on",
       %{context: context} do
    delegate(context, [run("done", 1, "completed")])
    context = codex(context, false)
    Delegation.finished(World.thread_id(context, "child"), "done", "completed")
    World.await_runs(context, "parent", ["failed"], 15_000)
    assert told(context, "<delegated_task_result") == 0

    # Off still, whatever else changes.
    context = World.update_settings(context, %{"enableAssistantStreaming" => true})
    assert [%{"status" => "failed"}] = World.runs(context, "parent")

    context = codex(context, true)
    World.await_state(context, "parent", fn _ -> told(context, "<delegated_task_result") == 1 end)
    assert delivery(context) == "delivered"

    context = context |> codex(false) |> codex(true)
    assert told(context, "<delegated_task_result") == 1
    assert length(World.runs(context, "parent")) == 2
  end

  test "a held queue's notice that came while the provider was off starts a turn once it is on",
       %{context: context} do
    delegate(context, [
      run("done", 1, "completed"),
      run("waiting", 2, "queued", %{"queueHeld" => true})
    ])

    context = codex(context, false)
    Delegation.finished(World.thread_id(context, "child"), "done", "completed")
    context = codex(context, true)
    World.await_state(context, "parent", fn _ -> told(context, "<delegated_task_held") == 1 end)

    context = context |> codex(false) |> codex(true)
    assert told(context, "<delegated_task_held") == 1
  end

  test "a result owed to an archived thread starts a turn once it is unarchived",
       %{context: context} do
    delegate(context, [run("done", 1, "completed")])
    parent = World.thread_id(context, "parent")

    {:ok, _} =
      HalC2.Streams.commit(parent, :thread, [
        {"subagent", "task",
         %{"s" => %{"status" => "completed", "result" => "all done", "completedAt" => @at}}},
        {"thread", parent, %{"s" => %{"archivedAt" => @at}}}
      ])

    HalC2.Streams.flush_shell(parent)
    HalC2.Orchestration.OwedResults.sync()
    assert World.runs(context, "parent") == []

    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "thread.unarchive",
        "commandId" => "unarchive",
        "threadId" => parent
      })

    World.await_state(context, "parent", fn _ -> told(context, "<delegated_task_result") == 1 end)
    assert delivery(context) == "delivered"
  end

  # "parent" delegated a task to "child", whose runs are `runs`.
  defp delegate(context, runs) do
    {parent, child} = {World.thread_id(context, "parent"), World.thread_id(context, "child")}

    {:ok, _} =
      HalC2.Streams.commit(child, :thread, [
        {"thread", child,
         %{
           "s" => %{
             "lineage" => %{"relationshipToParent" => "subagent", "parentThreadId" => parent}
           }
         }}
        | runs
      ])

    {:ok, _} =
      HalC2.Streams.commit(parent, :thread, [
        {"subagent", "task",
         %{
           "s" => %{
             "id" => "task",
             "origin" => "app_owned",
             "childThreadId" => child,
             "completionWake" => "always",
             "completionDelivery" => %{"state" => "pending", "observedByRunId" => nil},
             "status" => "running",
             "title" => "where are we",
             "startedAt" => @at
           }
         }},
        {"node", "task",
         %{"s" => %{"id" => "task", "kind" => "subagent", "status" => "running"}}},
        {"turn-item", "turn-item:subagent:task",
         %{
           "s" => %{
             "id" => "turn-item:subagent:task",
             "nodeId" => "task",
             "ordinal" => 1,
             "type" => "subagent",
             "status" => "running"
           }
         }}
      ])
  end

  defp run(id, ordinal, status, extra \\ %{}) do
    run = %{"id" => id, "ordinal" => ordinal, "status" => status, "requestedAt" => @at}
    ended = if status == "completed", do: %{"completedAt" => @at}, else: %{}
    {"run", id, %{"s" => run |> Map.merge(ended) |> Map.merge(extra)}}
  end

  defp codex(context, on) do
    World.update_settings(context, %{
      "projectSettingsOverrides" => %{
        World.project(context).id => %{"providerInstances" => %{"codex" => %{"enabled" => on}}}
      }
    })
  end

  defp delivery(context),
    do:
      StreamState.get(World.state(context, "parent"), "subagent")["task"]["completionDelivery"][
        "state"
      ]

  # How many turns the caller's agent was given with `text` in them.
  defp told(context, text) do
    context
    |> World.codex_requests("turn/start")
    |> Enum.count(&(inspect(&1, limit: :infinity, printable_limit: :infinity) =~ text))
  end
end
