defmodule HalC2.Steps.Threads.ThreadTags do
  @moduledoc "Steps for `features/threads/tags.feature`, over the RPCs a client calls."
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.Projection.JS
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  # The newest is first in Active.
  step "the threads {string} and {string} in that order in Active",
       %{args: [first, second]} = context do
    context =
      context
      |> World.create_project("shop")
      |> World.create_thread(second)
      |> World.create_thread(first)
      |> World.patch_thread(second, %{"createdAt" => World.iso_from_now(-World.days(1))})

    World.await_row(World.thread_id(context, second), &(JS.epoch_ms(&1["createdAt"]) < today()))
    assert active(context) == [first, second]
    context
  end

  step "a client tags {string} with {string}", %{args: [title, tag]} = context do
    before = Map.new(context.threads, fn {title, _} -> {title, World.row(context, title)} end)
    context |> tag(title, tag, true) |> Map.put(:rows_before, before)
  end

  step("a client removes the tag {string} from {string}", %{args: [tag, title]} = context,
    do: tag(context, title, tag, false)
  )

  # A thread the scenario does not have yet is set up with the tag; it has a finished run,
  # so it can be forked.
  step "{string} carries the tag {string}", %{args: [title, tag]} = context do
    context =
      if context[:threads][title],
        do: context,
        else: context |> add(title) |> tag(title, tag, true)

    assert tag in tags(context, title)
    context
  end

  step "{string} carries the tags {string} and {string}", %{args: [title, a, b]} = context do
    context = context |> add(title) |> tag(title, a, true) |> tag(title, b, true)
    assert tags(context, title) == [a, b]
    context
  end

  step "{string} carries only the tag {string}", %{args: [title, tag]} = context do
    assert tags(context, title) == [tag]
    context
  end

  step "the threads are still in the same order", context do
    before = context.rows_before
    assert active(context) == active(before)
    # Whatever a client orders or groups by, nothing but the tags moved.
    for {title, row} <- before,
        do: assert(Map.delete(World.row(context, title), "tags") == Map.delete(row, "tags"))

    context
  end

  step "the fork carries the tag {string}", %{args: [tag]} = context do
    assert {:ok, _} = context.reply
    World.await_row(context.fork_id, & &1)
    assert tags(put_in(context, [:threads, "the fork"], context.fork_id), "the fork") == [tag]
    context
  end

  step "the settings file's hidden tags list holds {string} and the number {int}",
       %{args: [tag, number]} = context do
    Mc.ensure(HalC2.Settings)
    others = %{"hideTaggedThreads" => true, "defaultRuntimeMode" => "approval-required"}
    text = JSON.encode!(Map.put(others, "hiddenThreadTags", [tag, number]))
    File.write!(Path.join(HalC2.Paths.config_dir(), "settings.json"), text)
    # As the MC finds a file edited beside it.
    send(HalC2.Settings, :check)
    :sys.get_state(HalC2.Settings)
    Map.put(context, :other_settings, others)
  end

  # "the MC reads its settings" is `ClaudeIdleCompaction`'s: what a client is then sent, in
  # `context.read_settings`.

  # Hiding is the client's, by the tags the MC serves.
  step "threads tagged {string} are hidden", %{args: [tag]} = context do
    assert %{"hideTaggedThreads" => true, "hiddenThreadTags" => [^tag]} = context.read_settings
    context
  end

  step "the other settings are kept", context do
    assert Map.take(context.read_settings, Map.keys(context.other_settings)) ==
             context.other_settings

    context
  end

  defp add(context, title) do
    context =
      if context[:projects] in [nil, %{}],
        do: World.create_project(context, "shop"),
        else: context

    context |> World.create_thread(title) |> World.add_run(title, "completed")
  end

  defp tag(context, title, tag, tagged) do
    id = World.thread_id(context, title)
    command = %{"type" => "thread.tag.set", "threadId" => id, "tag" => tag, "tagged" => tagged}
    {{:ok, _}, context} = World.dispatch(context, command)
    :ok = HalC2.Streams.flush_shell(id)
    :ok = GenServer.call(HalC2.Shell, :sync)
    context
  end

  # The thread's tags, which its row in the lists has to say too.
  defp tags(context, title) do
    :ok = HalC2.Streams.flush_shell(World.thread_id(context, title))
    :ok = GenServer.call(HalC2.Shell, :sync)
    tags = World.thread(context, title)["tags"] || []
    assert (World.row(context, title)["tags"] || []) == tags
    tags
  end

  defp today, do: System.os_time(:millisecond) - World.days(1) + 60_000

  # Active, as `sidebar.logic.ts` orders the threads nobody has arranged.
  defp active(%{threads: threads} = context),
    do: active(Map.new(threads, fn {title, _} -> {title, World.row(context, title)} end))

  defp active(rows) do
    rows
    |> Enum.sort_by(fn {_, row} ->
      {-max(JS.epoch_ms(row["createdAt"]), JS.epoch_ms(row["unsettledAt"]) || 0), row["id"]}
    end)
    |> Enum.map(&elem(&1, 0))
  end
end
