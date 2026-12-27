defmodule HalC2.ClaudeWakeOriginTest do
  # Work Claude starts in a wake belongs to the wake's run, also when a user's turn
  # takes the wake over and replays its messages. Regression (PR #2919 review): the
  # replay gave a background command the user's run, so a flow's wake lost its origin.
  # A wake answers every run whose work its notices end.
  use ExUnit.Case, async: false

  alias HalC2.Claude.ThreadRuntime
  alias HalC2.StreamState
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

  # Regression (#2989): notices of work two runs started, held together, wake Claude
  # once, and that wake answers both runs. It named only the oldest notice's, so a flow
  # whose task ended into another flow's wake heard its own turn as that flow's.
  test "two-run wake", %{context: context} do
    id = World.thread_id(context, @thread)

    for {text, n} <- [{"background commands: build", 2}, {"background commands: lint", 3}] do
      World.post_message(context, @thread, text)
      World.await_runs(context, @thread, List.duplicate("completed", n))
    end

    [_, %{"id" => build_run}, %{"id" => lint_run}] =
      Enum.sort_by(World.runs(context, @thread), & &1["ordinal"])

    pid = runtime(context)
    work = :sys.get_state(pid).work
    tasks = :sys.get_state(pid).tasks

    [{build_task, build_tool}, {lint_task, lint_tool}] =
      Enum.sort_by(tasks, fn {_task, tool} -> work[tool].origin_run_id == lint_run end)

    assert work[build_tool].origin_run_id == build_run
    assert work[lint_tool].origin_run_id == lint_run
    {:ok, _} = ThreadRuntime.await_background(id, [build_task, lint_task], true)

    # Both commands end between turns, their notices held for Claude's answer, which
    # then comes as one wake.
    for {task, tool} <- [{build_task, build_tool}, {lint_task, lint_tool}] do
      says(pid, %{
        "type" => "system",
        "subtype" => "task_notification",
        "task_id" => task,
        "tool_use_id" => tool,
        "status" => "completed",
        "summary" => "#{tool} passed"
      })
    end

    says(pid, %{
      "type" => "assistant",
      "message" => %{
        "id" => "m-both",
        "content" => [%{"type" => "text", "text" => "Both passed"}]
      }
    })

    World.await_value(context, @thread, fn state ->
      state |> StreamState.list("message") |> Enum.any?(& &1["providerWake"])
    end)

    assert [wake] =
             context
             |> World.stream(@thread)
             |> StreamState.list("message")
             |> Enum.filter(& &1["providerWake"])

    assert wake["originRunId"] == build_run
    assert wake["originRunIds"] == [build_run, lint_run]

    says(pid, %{"type" => "result", "subtype" => "success", "is_error" => false, "result" => "ok"})
  end

  # PR #4250 review: the meter's compaction point was gone while a wake ran.
  test "a wake's meter", %{context: context, tmp_dir: dir} do
    config = Path.join(dir, "claude-config")
    File.mkdir_p!(config)
    File.write!(Path.join(config, "settings.json"), ~s({"autoCompactWindow": 150000}))
    World.put_os_env("CLAUDE_CONFIG_DIR", config)
    for name <- ["DISABLE_COMPACT", "DISABLE_AUTO_COMPACT"], do: World.put_os_env(name, nil)

    pid = runtime(context)

    says(pid, %{
      "type" => "assistant",
      "message" => %{
        "id" => "m-wake",
        "content" => [%{"type" => "text", "text" => "The build passed"}],
        "usage" => %{"input_tokens" => 1_000, "output_tokens" => 10}
      }
    })

    says(pid, %{"type" => "result", "subtype" => "success", "is_error" => false, "result" => "ok"})

    World.await_runs(context, @thread, ["completed", "completed"])
    wake = context |> World.runs(@thread) |> Enum.max_by(& &1["ordinal"])

    assert [%{"tokenUsage" => usage}] =
             context
             |> World.entities(@thread, "provider-turn")
             |> Enum.filter(&String.ends_with?(&1["id"], wake["id"]))

    assert usage["usedTokens"] == 1_010
    assert usage["autoCompactThreshold"] == 117_000
  end

  defp says(pid, message),
    do: send(pid, {:claude, :sys.get_state(pid).session, {:message, message}})

  defp runtime(context) do
    [{pid, _}] = Registry.lookup(HalC2.Claude.Registry, World.thread_id(context, @thread))
    pid
  end
end
