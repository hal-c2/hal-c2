defmodule HalC2.ForkFreshRowTest do
  # A fork takes its source's history and settings, never the place the user gave the
  # source, what the source waits for or where it is moving (upstream #28378).
  use ExUnit.Case, async: false

  alias HalC2.{Orchestration, StreamState}
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    context =
      %{mc: Mc.start(dir), clients: %{}, projects: %{}, threads: %{}}
      |> World.create_project("shop")
      |> World.create_thread("Plan")
      |> World.add_run("Plan", "completed")

    %{context: context}
  end

  test "a fork has none of its source's place, waits or move", %{context: context} do
    at = "2026-01-01T00:00:00.000Z"

    own = %{
      "pinnedAt" => at,
      "pinOrderKey" => "b",
      "activeOrderKey" => "c",
      "settledOverride" => "active",
      "unsettledAt" => at,
      "autoSettleDisabledAt" => at,
      "snoozedUntil" => "2099-01-01T00:00:00.000Z",
      "snoozedAt" => at,
      "lastSnoozeWakeAt" => at,
      "limitRecovery" => %{"runId" => "run-1"},
      "settleRequest" => %{"requestedAt" => at},
      "watchesStoppedAt" => at,
      "moving" => %{"id" => "move-1", "mc" => "b@host", "label" => "Laptop"},
      "movedTo" => %{"mc" => "b@host", "label" => "Laptop", "at" => at},
      "lineage" => %{
        "parentThreadId" => "th-parent",
        "relationshipToParent" => "subagent",
        "rootThreadId" => "th-parent"
      }
    }

    context =
      context
      |> World.patch_thread("Plan", Map.put(own, "branch", "feature/plan"))
      |> World.fork_thread("Plan", "Fork")

    fork = World.thread(context, "Fork")

    for field <- Map.keys(own) -- ["lineage"],
        do: assert(fork[field] == nil, "the fork kept #{field}: #{inspect(fork[field])}")

    assert fork["lineage"]["relationshipToParent"] == "fork"
    assert fork["lineage"]["parentThreadId"] == World.thread_id(context, "Plan")
    assert fork["branch"] == "feature/plan"
    # The source keeps all of it.
    assert Map.take(World.thread(context, "Plan"), Map.keys(own)) == own
  end

  test "pinning a settled thread records its return, and a pinned one's stays", %{
    context: context
  } do
    id = World.thread_id(context, "Plan")
    {:ok, _} = Orchestration.dispatch(%{"type" => "thread.settle", "threadId" => id})
    {:ok, _} = Orchestration.dispatch(%{"type" => "thread.pin", "threadId" => id})
    back = thread(id)["unsettledAt"]
    assert is_binary(back)

    {:ok, _} = Orchestration.dispatch(%{"type" => "thread.pin", "threadId" => id})
    {:ok, _} = Orchestration.dispatch(%{"type" => "thread.unpin", "threadId" => id})

    assert %{"unsettledAt" => ^back, "settledOverride" => "active", "pinnedAt" => nil} =
             thread(id)
  end

  defp thread(id), do: StreamState.get(HalC2.Streams.state(id), "thread")[id]
end
