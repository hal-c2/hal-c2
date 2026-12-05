defmodule HalC2.Steps.Space.Coediting do
  @moduledoc """
  Steps for `features/space/co-editing.feature` (#1972). Both editors read a
  block once — its id, words and revision kept as `context.coedit_read` —
  then each writes from that read: the user over `space.block.update`, the
  agent through `hal_c2_page_block_update`, as `HalC2.Steps.Space.PageTools`
  calls the tools. Settling goes over `space.block.resolveConflict`.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.{Space, StreamState, Streams}
  alias HalC2.Test.Mc.World

  step "the user and the agent in {string} have both read the block {string}",
       %{args: [_thread, text]} = context do
    block = block(context, text)

    Map.put(context, :coedit_read, %{
      "blockId" => block["id"],
      "baseText" => block["text"],
      "baseRevision" => block["revision"] || 0
    })
  end

  step "the user changes what they read to {string}", %{args: [next]} = context do
    payload =
      Map.merge(context.coedit_read, %{"spaceId" => context.space, "text" => next})

    {reply, context} = World.call(context, "space.block.update", payload)
    assert {:ok, %{"block" => %{"text" => ^next}}} = reply
    context
  end

  step "the agent in {string} changes what it read to {string}, summarised as {string}",
       %{args: [thread, next, summary]} = context do
    arguments =
      Map.merge(context.coedit_read, %{
        "spaceId" => context.space,
        "text" => next,
        "summary" => summary
      })

    Map.put(
      context,
      :page_tool,
      World.mcp_tool(context, thread, "hal_c2_page_block_update", arguments)
    )
  end

  step "the agent in {string} changes what it read to {string} without the words it read",
       %{args: [thread, next]} = context do
    arguments =
      context.coedit_read
      |> Map.delete("baseText")
      |> Map.merge(%{"spaceId" => context.space, "text" => next})

    Map.put(
      context,
      :page_tool,
      World.mcp_tool(context, thread, "hal_c2_page_block_update", arguments)
    )
  end

  step "the agent is told of a conflict it must not retry", context do
    assert {:error, "conflict", message} = context.page_tool
    assert message =~ "Do not retry"
    context
  end

  step "the block {string} says its last edit was an agent's, summarised as {string}",
       %{args: [text, summary]} = context do
    assert %{"editOrigin" => "agent", "editSummary" => ^summary} = block(context, text)
    context
  end

  step "the block {string} carries a conflict proposing {string}",
       %{args: [text, proposed]} = context do
    assert %{"conflict" => %{"text" => ^proposed, "currentText" => ^text}} =
             block(context, text)

    context
  end

  # After later edits land, the conflict keeps the words it was made against.
  step "the block {string} still carries the conflict proposing {string}",
       %{args: [text, proposed]} = context do
    assert %{"conflict" => %{"text" => ^proposed}} = block(context, text)
    context
  end

  step "the block {string} carries no conflict", %{args: [text]} = context do
    refute block(context, text)["conflict"]
    context
  end

  step "the user settles the conflict on {string} with {string}",
       %{args: [text, next]} = context do
    settle(context, text, %{"text" => next})
  end

  step "the user settles the conflict on {string} keeping its words",
       %{args: [text]} = context do
    settle(context, text, %{})
  end

  defp settle(context, text, extra) do
    payload =
      Map.merge(
        %{"spaceId" => context.space, "blockId" => block(context, text)["id"]},
        extra
      )

    {reply, context} = World.call(context, "space.block.resolveConflict", payload)
    assert {:ok, %{"block" => settled}} = reply
    refute settled["conflict"]
    context
  end

  defp state(context), do: Streams.state(Space.stream_id(context.space))

  defp block(context, text),
    do: Enum.find(Map.values(StreamState.get(state(context), "block")), &(&1["text"] == text))
end
