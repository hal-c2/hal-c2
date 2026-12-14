defmodule HalC2.ScheduledTasksDestinationsTest do
  use ExUnit.Case, async: false

  alias HalC2.ScheduledTasks

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    Application.put_env(:hal_c2, :home, dir)
    File.write!(Path.join(dir, "config.json"), "{}")
    start_supervised!(HalC2.Settings)
    start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
    start_supervised!(HalC2.Streams)
    start_supervised!(HalC2.Shell)
    start_supervised!(ScheduledTasks)
    start_supervised!(HalC2.Flows.Supervisor)
    :ok = HalC2.Shell.subscribe(self())

    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "thread.create",
        "threadId" => "elsewhere",
        "projectId" => "p2",
        "title" => "Elsewhere",
        "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5"},
        "runtimeMode" => "full-access",
        "interactionMode" => "default"
      })

    assert_receive {:hal_c2_shell, {:rows, _, [{"elsewhere", {"thread", _}}]}}, 5_000
    :ok
  end

  defp save(input) do
    ScheduledTasks.upsert(
      Map.merge(
        %{
          "id" => "t1",
          "title" => "t1",
          "prompt" => "go",
          "enabled" => true,
          "schedule" => %{"type" => "interval", "everyMs" => 60_000},
          "projectId" => "p1"
        },
        input
      )
    )
  end

  defp message({:error, %{"message" => message}}), do: message

  test "a task cannot send its runs to a thread in another project" do
    assert message(save(%{"threadMode" => "continue", "threadId" => "elsewhere"})) ==
             "That thread is in another project. Pick a thread in the task's project."

    assert {:ok, _} =
             save(%{"projectId" => "p2", "threadMode" => "continue", "threadId" => "elsewhere"})
  end

  test "a task refuses a thread mode it does not know, and keeps what it had" do
    assert {:ok, _} = save(%{})
    assert message(save(%{"threadMode" => "sideways"})) == "The thread mode is not valid."
    {:ok, %{"tasks" => [task]}} = ScheduledTasks.list()
    assert task["threadMode"] == "new_thread"
  end
end
