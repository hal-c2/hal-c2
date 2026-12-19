defmodule HalC2.ClaudeWakeOriginTest do
  # Work Claude starts in a wake belongs to the wake's run, also when a user's turn
  # takes the wake over and replays its messages. Regression (PR #2919 review): the
  # replay gave a background command the user's run, so a flow's wake lost its origin.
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

  # A background command a taken-over wake started keeps the wake's run. (A short
  # name: the fake provider's socket lives under the test's tmp_dir.)
  test "taken-over wake", %{context: context} do
    [%{"id" => first_run}] = World.runs(context, @thread)
    pid = runtime(context)
    :ok = :sys.suspend(pid)

    # Between turns Claude opens a wake and starts a background command in it.
    says(pid, %{
      "type" => "assistant",
      "message" => %{
        "id" => "m-wake",
        "content" => [
          %{
            "type" => "tool_use",
            "id" => "tool-bg",
            "name" => "Bash",
            "input" => %{"command" => "sleep 60", "run_in_background" => true}
          }
        ]
      }
    })

    # The user's turn goes on the stream before the runtime reads the wake, and takes
    # it over when it starts; the fake holds its turn ("wait") open.
    send_task = Task.async(fn -> World.post_message(context, @thread, "wait for me") end)
    World.await_value(context, @thread, fn _ -> length(World.runs(context, @thread)) == 2 end)
    :ok = :sys.resume(pid)
    Task.await(send_task)

    World.await_provider_log(context, "claude", fn _ ->
      Enum.count(World.provider_log(context, "claude"), &(&1["in"]["type"] == "user")) == 2
    end)

    # The wake's own run queues behind the user's.
    [_, %{"id" => user_run} | _] = World.runs(context, @thread)
    assert user_run != first_run
    assert %{origin_run_id: ^first_run} = :sys.get_state(pid).work["tool-bg"]
  end

  defp says(pid, message),
    do: send(pid, {:claude, :sys.get_state(pid).session, {:message, message}})

  defp runtime(context) do
    [{pid, _}] = Registry.lookup(HalC2.Claude.Registry, World.thread_id(context, @thread))
    pid
  end
end
