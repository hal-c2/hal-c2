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

  describe "active_at/1" do
    defp sent(role, created, updated),
      do:
        {"thread.message-sent",
         %{
           "messageId" => role,
           "role" => role,
           "text" => "hi",
           "createdAt" => created,
           "updatedAt" => updated
         }}

    defp session(status, turn, at),
      do:
        {"thread.session-set",
         %{"session" => %{"status" => status, "activeTurnId" => turn, "updatedAt" => at}}}

    test "is when the thread was created while nothing was done in it" do
      {type, payload} = created()
      new = fold([{type, Map.put(payload, "createdAt", @at)}])
      assert V1Thread.active_at(new) == @at
    end

    test "is the end of the last turn, not a session closed while idle or a rename" do
      events = [
        created(),
        sent("user", "2026-09-01T01:00:00Z", "2026-09-01T09:00:00Z"),
        session("running", "turn-1", "2026-09-01T01:00:01Z"),
        sent("assistant", "2026-09-01T01:01:00Z", "2026-09-01T01:02:00Z"),
        session("ready", nil, "2026-09-01T01:03:00Z"),
        {"thread.meta-updated", %{"title" => "x", "updatedAt" => "2026-09-01T02:00:00Z"}},
        session("stopped", nil, "2026-09-01T03:00:00Z")
      ]

      assert events |> fold() |> V1Thread.active_at() == "2026-09-01T01:03:00Z"
    end

    test "is a checkpoint or a turn asked for that came later, and never a time that is none" do
      events = [
        created(),
        {"thread.turn-diff-completed",
         %{
           "turnId" => "turn-1",
           "checkpointTurnCount" => 1,
           "completedAt" => "2026-09-01T01:00:00Z"
         }},
        {"thread.turn-start-requested", %{"createdAt" => "2026-09-01T02:00:00Z"}},
        {"thread.turn-start-requested", %{"createdAt" => "soon"}}
      ]

      assert events |> Enum.take(2) |> fold() |> V1Thread.active_at() == "2026-09-01T01:00:00Z"
      assert events |> fold() |> V1Thread.active_at() == "2026-09-01T02:00:00Z"
    end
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
