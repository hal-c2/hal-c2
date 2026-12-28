defmodule HalC2.Steps.Threads.ThreadPlace do
  @moduledoc """
  Steps for where a thread is listed when it is new again: a fork
  (`features/threads/fork-and-lineage.feature`) and a settled thread that was pinned
  (`features/threads/pinning-and-order.feature`).
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.Orchestration.Settlement
  alias HalC2.Projection.JS
  alias HalC2.Test.Mc.World

  # --- fork-and-lineage.feature: a fork starts like a new thread -------------------------

  # Placed by the user's own commands, so every field a place is made of is set.
  step "{string} is pinned, never auto-settles and was started as another thread's subagent",
       %{args: [title]} = context do
    context = World.create_thread(context, "Caller")
    caller = World.thread_id(context, "Caller")

    context =
      context
      |> World.patch_thread(title, %{
        "createdAt" => World.iso_from_now(-World.days(3)),
        "lineage" => %{
          "parentThreadId" => caller,
          "relationshipToParent" => "subagent",
          "rootThreadId" => caller
        }
      })
      |> organize(title, "thread.active.reorder", %{"orderKey" => "m"})
      |> organize(title, "thread.auto-settle.set", %{"enabled" => false})
      |> organize(title, "thread.pin", %{"orderKey" => "m"})

    row = World.row(context, title)
    assert row["pinnedAt"] && row["pinOrderKey"] && row["activeOrderKey"]
    assert row["autoSettleDisabledAt"]
    context
  end

  step "the fork is not pinned and is at the top of Active", context do
    context = forked(context)
    row = World.row(context, "the fork")
    assert row["pinnedAt"] == nil and row["pinOrderKey"] == nil
    assert row["settledOverride"] == nil and row["snoozedUntil"] == nil
    assert ["the fork" | [_ | _]] = active(context)
    context
  end

  # Merely old enough is all it takes to settle a thread that may settle by itself.
  step "the fork settles on its own like any new thread", context do
    row = World.row(context, "the fork")
    assert row["autoSettleDisabledAt"] == nil

    rules = %{after_days: 3, on_merge: true, keep: false}
    later = System.os_time(:millisecond) + World.days(4)
    assert Settlement.candidate?(row, later)
    assert Settlement.settled_at(row, nil, later, rules)
    context
  end

  step "the fork is not listed as a subagent of any thread", context do
    lineage = World.row(context, "the fork")["lineage"]
    assert lineage["relationshipToParent"] == "fork"
    assert lineage["parentThreadId"] == World.thread_id(context, "Plan billing")
    context
  end

  # --- pinning-and-order.feature: pinning a settled thread brings it back ------------------

  step "{string} was created before {string} and is settled", %{args: [title, other]} = context do
    before = JS.epoch_ms(World.row(context, other)["createdAt"]) - World.days(1)

    context
    |> World.create_thread(title)
    |> World.patch_thread(title, %{"createdAt" => JS.iso(before)})
    |> organize(title, "thread.settle")
  end

  step "the user pins {string} and later unpins it", %{args: [title]} = context do
    pinned = organize(context, title, "thread.pin")
    row = World.row(pinned, title)

    pinned
    |> organize(title, "thread.unpin")
    |> Map.put(:pinned_at, row["pinnedAt"])
  end

  step "{string} is listed among the active threads as returned when it was pinned",
       %{args: [title]} = context do
    row = World.row(context, title)
    assert row["pinnedAt"] == nil and row["settledOverride"] == "active"
    assert row["unsettledAt"] == context.pinned_at
    context
  end

  step "it is not listed below {string} at the place it was created", %{args: [other]} = context do
    assert ["Delta" | rest] = active(context)
    assert other in rest
    context
  end

  # --- helpers -----------------------------------------------------------------------------

  defp forked(context) do
    assert {:ok, _} = context.reply
    World.await_row(context.fork_id, & &1)
    put_in(context, [:threads, "the fork"], context.fork_id)
  end

  # The sidebar's Active section: threads the user has not arranged first, the newest or
  # last returned at the top (`compareActiveThreads` of the clients).
  defp active(context) do
    context.threads
    |> Enum.map(fn {title, _} -> {title, World.row(context, title)} end)
    |> Enum.filter(fn {_, row} ->
      row["pinnedAt"] == nil and row["archivedAt"] == nil and row["settledOverride"] != "settled"
    end)
    |> Enum.sort_by(fn {_, row} ->
      returned = max(JS.epoch_ms(row["createdAt"]), JS.epoch_ms(row["unsettledAt"]) || 0)
      {row["activeOrderKey"] != nil, row["activeOrderKey"] || "", -returned}
    end)
    |> Enum.map(&elem(&1, 0))
  end

  defp organize(context, title, type, fields \\ %{}) do
    id = World.thread_id(context, title)

    {{:ok, _}, context} =
      World.dispatch(context, Map.merge(%{"type" => type, "threadId" => id}, fields))

    :ok = HalC2.Streams.flush_shell(id)
    :ok = GenServer.call(HalC2.Shell, :sync)
    context
  end
end
