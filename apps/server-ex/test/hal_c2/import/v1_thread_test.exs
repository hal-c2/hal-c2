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

  # hal-c2#2820: a payload that is a string, number or list raised.
  test "an event whose payload is not an object is skipped" do
    for payload <- ["gone", 7, [1, 2], nil, true],
        type <- [
          "thread.created",
          "thread.deleted",
          "thread.archived",
          "thread.message-sent",
          "thread.turn-diff-completed",
          "thread.reverted",
          "thread.session-set"
        ] do
      state = fold([created()])
      assert V1Thread.apply(state, type, payload, @at) == {state, []}
    end
  end

  test "an update with a damaged pull request link leaves the thread without one" do
    state = fold([created(), {"thread.meta-updated", %{"linkedPullRequest" => "broken"}}])

    assert state.thread["linkedPullRequest"] == nil
    assert state.thread["pullRequests"] == []
  end

  defp pr_link(number, source),
    do: %{
      "host" => "github.com",
      "repository" => "acme/shop",
      "number" => number,
      "url" => "https://github.com/acme/shop/pull/#{number}",
      "source" => source,
      "linkedAt" => @at,
      "snapshot" => nil,
      "stack" => nil
    }

  # hal-c2#2768: a link stored with its number's digits was unreadable, so the next
  # pull request event wrote the thread's links without it, tombstone and all.
  test "a link stored with its number as digits outlives the pull request events after it" do
    dismissed = pr_link("12", "stack-dismissed")
    synced = %{"snapshot" => %{"state" => "open"}, "stack" => nil}

    state =
      fold([
        created(),
        {"thread.pull-request-linked", %{"link" => dismissed}},
        {"thread.pull-request-linked", %{"link" => pr_link(5, "agent")}},
        {"thread.pull-request-synced", Map.merge(pr_link(5, "agent"), synced)},
        {"thread.pull-request-unlinked", pr_link(5, "agent")},
        {"thread.meta-updated",
         %{"linkedPullRequest" => Map.take(pr_link(7, "manual"), ~w(repository number url))}}
      ])

    assert [^dismissed, %{"number" => 7, "source" => "manual"}] = state.thread["pullRequests"]
  end

  test "a pull request link event no reader can read is skipped" do
    state =
      fold([
        created(),
        {"thread.pull-request-linked", %{"link" => pr_link(5, "agent")}},
        {"thread.pull-request-linked", %{"link" => pr_link(nil, "agent")}}
      ])

    assert [%{"number" => 5}] = state.thread["pullRequests"]
  end

  # hal-c2#2795: an unlink or sync event with no repository crashed the fold.
  test "an unlink or sync event no reader can read is skipped" do
    damaged = Map.delete(pr_link(5, "agent"), "repository")

    state =
      fold([
        created(),
        {"thread.pull-request-linked", %{"link" => pr_link(5, "agent")}},
        {"thread.pull-request-synced",
         Map.merge(damaged, %{"snapshot" => %{"state" => "merged"}, "stack" => nil})},
        {"thread.pull-request-unlinked", damaged},
        {"thread.pull-request-unlinked", Map.put(damaged, "repository", nil)}
      ])

    assert [%{"number" => 5, "snapshot" => nil}] = state.thread["pullRequests"]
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
