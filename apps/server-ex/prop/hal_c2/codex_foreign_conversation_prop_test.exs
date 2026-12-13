defmodule HalC2.CodexForeignConversationPropTest do
  @moduledoc """
  One Codex app-server can carry conversations besides the thread's own (a reviewer's,
  another thread's): whatever any of them reports while this thread's turn runs, in
  any order, leaves the thread's runtime as it was.
  """

  use ExUnit.Case, async: true
  use PropCheck

  alias HalC2.Codex.ThreadRuntime

  @own "own-conversation"

  property "notifications of another conversation change nothing of this thread's turn" do
    forall reports <- list(report()) do
      state = %{
        native_thread_id: @own,
        turn: %{id: "active", native_turn_id: "own-turn"},
        memory_threads: %{},
        subagents: %{},
        background: %{},
        persistent: %{},
        items: %{}
      }

      Enum.reduce(reports, state, fn {method, params}, current ->
        message = {:json_rpc, self(), {:notification, method, params}}
        {:noreply, next} = ThreadRuntime.handle_info(message, current)
        next
      end) == state
    end
  end

  # What a conversation reports: its turn's progress, output and end.
  defp report do
    let [thread <- foreign(), turn <- utf8(), item <- utf8(), text <- utf8()] do
      oneof([
        {"turn/started", %{"threadId" => thread, "turn" => %{"id" => turn}}},
        {"turn/completed",
         %{"threadId" => thread, "turn" => %{"id" => turn, "status" => "completed"}}},
        {"item/started",
         %{
           "threadId" => thread,
           "turnId" => turn,
           "item" => %{"id" => item, "type" => "agentMessage", "text" => ""}
         }},
        {"item/agentMessage/delta",
         %{"threadId" => thread, "turnId" => turn, "itemId" => item, "delta" => text}},
        {"item/started",
         %{
           "threadId" => thread,
           "turnId" => turn,
           "item" => %{"id" => item, "type" => "commandExecution", "command" => text}
         }},
        {"item/commandExecution/outputDelta",
         %{"threadId" => thread, "turnId" => turn, "itemId" => item, "delta" => text}},
        {"item/completed",
         %{
           "threadId" => thread,
           "turnId" => turn,
           "item" => %{"id" => item, "type" => "agentMessage", "text" => text}
         }},
        {"error", %{"threadId" => thread, "turnId" => turn, "error" => %{"message" => text}}},
        {"model/rerouted", %{"threadId" => thread, "toModel" => text}},
        {"thread/goal/cleared", %{"threadId" => thread}}
      ])
    end
  end

  defp foreign, do: such_that(thread <- utf8(), when: thread != @own)
end
