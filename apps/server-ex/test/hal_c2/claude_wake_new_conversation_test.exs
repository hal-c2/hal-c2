defmodule HalC2.ClaudeWakeNewConversationTest do
  # A wake whose run waits behind a user's turn that starts a new conversation keeps
  # its messages. Regression (#2579, main check run 49537337601): the new conversation
  # released Claude's runtime, which still held the wake, so its run replayed nothing
  # and ended completed instead of failing on the gateway's limit.
  use ExUnit.Case, async: false

  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  @moduletag :tmp_dir
  @thread "Build"

  setup %{tmp_dir: dir} do
    context =
      %{mc: Mc.start(dir), clients: %{}, projects: %{}, threads: %{}}
      |> World.create_project("shop")
      |> then(&World.put_client(&1, World.client(&1)))
      |> World.fake_providers()
      |> World.launch_on(@thread, "claudeAgent", "hello")

    World.await_runs(context, @thread, ["completed"])
    {:ok, context: context}
  end

  test "a new conversation keeps a queued wake", %{context: context} do
    # The fake reports no usage, so the runs fill the window the MC assumes: the
    # second wake's user turn starts a new conversation.
    gateway_wake(context, 2)
    World.await_runs(context, @thread, ~w(completed completed failed))
    gateway_wake(context, 3)

    World.await_runs(context, @thread, ~w(completed completed failed completed failed))

    [provider_thread] = World.entities(context, @thread, "provider-thread")
    user_run = Enum.find(World.runs(context, @thread), &(&1["ordinal"] == 4))
    assert provider_thread["nativeSinceRunOrdinal"] == user_run["ordinal"]
  end

  # A subagent a wake launched in the background stops with the session the new
  # conversation's release stops. Regression (#2740): the wake's run replayed its launch
  # once that session was gone, and the subagent ran for good.
  test "a subagent a released wake launched ends with its session", %{context: context} do
    gateway_wake(context, 2)
    World.await_runs(context, @thread, ~w(completed completed failed))

    # Claude launches a subagent in a wake and ends it while the runtime is held, and
    # the user's message, which starts a new conversation, is sent before it is let go.
    pid = runtime(context)
    :ok = :sys.suspend(pid)

    says(pid, %{
      "type" => "assistant",
      "message" => %{
        "id" => "m-agent",
        "content" => [
          %{
            "type" => "tool_use",
            "id" => "agent-1",
            "name" => "Agent",
            "input" => %{
              "description" => "Check",
              "prompt" => "Check",
              "run_in_background" => true
            }
          }
        ]
      }
    })

    says(pid, %{
      "type" => "system",
      "subtype" => "task_started",
      "task_id" => "task-agent-1",
      "tool_use_id" => "agent-1",
      "description" => "Check",
      "task_type" => "local_agent",
      "is_backgrounded" => true
    })

    says(pid, %{"type" => "result", "subtype" => "success", "is_error" => false})
    send_task = Task.async(fn -> World.post_message(context, @thread, "hello") end)

    World.await_value(context, @thread, fn _ -> length(World.runs(context, @thread)) == 4 end)
    :ok = :sys.resume(pid)
    Task.await(send_task)

    World.await_runs(context, @thread, ~w(completed completed failed completed completed))
    [provider_thread] = World.entities(context, @thread, "provider-thread")
    assert provider_thread["nativeSinceRunOrdinal"] == 4

    assert World.await_value(context, @thread, fn _ ->
             match?(
               [%{"status" => "interrupted"}],
               World.entities(context, @thread, "subagent")
             )
           end)
  end

  # Claude ends a wake on a gateway's limit while the runtime is held, and the user's
  # message ("wait", which the fake holds open) goes on the stream first: the wake's
  # run queues behind the user's turn, and replays the limit once that turn ends.
  defp gateway_wake(context, prompts) do
    pid = runtime(context)
    :ok = :sys.suspend(pid)
    text = "API Error: 429 (reset after 4m 6s)"

    says(pid, %{
      "type" => "assistant",
      "message" => %{
        "id" => "m-wake-#{prompts}",
        "content" => [%{"type" => "text", "text" => text}]
      }
    })

    says(pid, %{
      "type" => "result",
      "subtype" => "success",
      "is_error" => true,
      "api_error_status" => 429,
      "terminal_reason" => "completed",
      "result" => text
    })

    runs = length(World.runs(context, @thread))
    send_task = Task.async(fn -> World.post_message(context, @thread, "wait for me") end)

    World.await_value(context, @thread, fn _ ->
      length(World.runs(context, @thread)) == runs + 1
    end)

    :ok = :sys.resume(pid)
    Task.await(send_task)

    World.await_provider_log(context, "claude", fn _ ->
      Enum.count(World.provider_log(context, "claude"), &(&1["in"]["type"] == "user")) ==
        prompts
    end)

    says(runtime(context), %{"type" => "result", "subtype" => "success", "is_error" => false})
  end

  defp says(pid, message),
    do: send(pid, {:claude, :sys.get_state(pid).session, {:message, message}})

  defp runtime(context) do
    [{pid, _}] = Registry.lookup(HalC2.Claude.Registry, World.thread_id(context, @thread))
    pid
  end
end
