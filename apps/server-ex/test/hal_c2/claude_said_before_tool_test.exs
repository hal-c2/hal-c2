defmodule HalC2.ClaudeSaidBeforeToolTest do
  # Claude 5.1 and later send what they write for the user just before a tool call as a
  # thinking block, which showed as thinking only (upstream #18364).
  use ExUnit.Case, async: false

  alias HalC2.StreamState
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  @moduletag :tmp_dir
  @thread "Said"

  setup %{tmp_dir: dir} do
    context =
      %{mc: Mc.start(dir), clients: %{}, projects: %{}, threads: %{}}
      |> World.create_project("shop")
      |> then(&World.put_client(&1, World.client(&1)))
      |> World.fake_providers()
      |> World.launch_on(@thread, "claudeAgent", "wait for me")

    World.await_running(context, @thread)
    World.await_provider_log(context, "claude", &(get_in(&1, ["in", "type"]) == "user"))
    {:ok, context: context}
  end

  for {model, type} <- [
        {"claude-opus-5-5", "assistant_message"},
        {"claude-fable-5-1-20260901", "assistant_message"},
        {"claude-nova-6", "assistant_message"},
        {"claude-opus-5", "reasoning"},
        {"claude-opus-5-20260301", "reasoning"},
        {"claude-sonnet-4-6", "reasoning"}
      ] do
    test "#{model}'s thought right before a tool call shows as #{type}", %{context: context} do
      block(context, unquote(model), thinking("Planning."))
      block(context, unquote(model), thinking("Found it."))
      block(context, unquote(model), tool())

      state = World.state(context, @thread)
      assert [%{"type" => "reasoning"}, said] = written(state)
      assert %{"type" => unquote(type), "text" => "Found it.", "streaming" => false} = said
      assert StreamState.fetch(state, "node", said["nodeId"])["kind"] == unquote(type)

      if unquote(type) == "assistant_message" do
        assert %{"text" => "Found it.", "role" => "assistant", "streaming" => false} =
                 StreamState.fetch(state, "message", said["messageId"])
      end
    end
  end

  test "a thought not right before a call of its own message stays one", %{context: context} do
    model = "claude-opus-5-5"
    block(context, model, thinking("Before text."))
    block(context, model, %{"type" => "text", "text" => "An answer."})
    block(context, model, tool())
    block(context, model, thinking("Before another message."))
    block(context, model, tool(), "m2")
    block(context, model, thinking("  "), "m3")
    block(context, model, tool(), "m3")

    assert [{"reasoning", "Before text."}, {"assistant_message", "An answer."} | rest] =
             for(
               i <- written(World.state(context, @thread)),
               String.trim(i["text"]) != "",
               do: {i["type"], i["text"]}
             )

    assert rest == [{"reasoning", "Before another message."}]
  end

  defp written(state) do
    state
    |> StreamState.list("turn-item")
    |> Enum.filter(&(&1["type"] in ["reasoning", "assistant_message"]))
    |> Enum.sort_by(& &1["ordinal"])
  end

  defp thinking(text), do: %{"type" => "thinking", "thinking" => text}

  defp tool do
    id = "tool-#{System.unique_integer([:positive])}"
    %{"type" => "tool_use", "id" => id, "name" => "Bash", "input" => %{"command" => "ls"}}
  end

  # Claude Code sends a complete message one block per event, under the message's id.
  defp block(context, model, block, id \\ "m1") do
    [{pid, _}] = Registry.lookup(HalC2.Claude.Registry, World.thread_id(context, @thread))
    message = %{"id" => id, "model" => model, "content" => [block]}
    event = %{"type" => "assistant", "message" => message}
    send(pid, {:claude, :sys.get_state(pid).session, {:message, event}})
    :sys.get_state(pid)
  end
end
