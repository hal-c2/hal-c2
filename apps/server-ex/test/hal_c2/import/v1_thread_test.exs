defmodule HalC2.Import.V1ThreadTest do
  use ExUnit.Case, async: true

  alias HalC2.Import.V1Thread

  @at "2026-09-01T00:00:00Z"

  defp fold(events) do
    Enum.reduce(events, V1Thread.new("t"), fn {type, payload}, state ->
      {state, _changes} = V1Thread.apply(state, type, payload, @at)
      state
    end)
  end

  defp created,
    do:
      {"thread.created",
       %{
         "threadId" => "t",
         "projectId" => "p",
         "title" => "Work",
         "modelSelection" => %{"instanceId" => "claudeAgent", "model" => "opus"}
       }}

  # Found by prop/hal_c2/import_v1_thread_prop_test.exs: the fold crashed on this.
  test "an update with a damaged model selection keeps the thread's" do
    state = fold([created(), {"thread.meta-updated", %{"modelSelection" => 5}}])

    assert state.thread["modelSelection"] == %{"instanceId" => "claudeAgent", "model" => "opus"}
    assert state.thread["providerInstanceId"] == "claudeAgent"
  end

  test "an update with a damaged pull request link leaves the thread without one" do
    state = fold([created(), {"thread.meta-updated", %{"linkedPullRequest" => "broken"}}])

    assert state.thread["linkedPullRequest"] == nil
    assert state.thread["pullRequests"] == []
  end

  test "updates with unknown modes fall back to the defaults" do
    state =
      fold([
        created(),
        {"thread.runtime-mode-set", %{"runtimeMode" => "yolo"}},
        {"thread.interaction-mode-set", %{"interactionMode" => "chat"}}
      ])

    assert state.thread["runtimeMode"] == "full-access"
    assert state.thread["interactionMode"] == "default"
  end
end
