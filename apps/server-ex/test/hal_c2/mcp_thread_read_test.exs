defmodule HalC2.McpThreadReadTest do
  use ExUnit.Case, async: false

  alias HalC2.{Store, Streams}
  alias HalC2.Mcp.Tools
  alias HalC2.Orchestration.Fork
  alias HalC2.Projection.Timeline

  @at "2026-12-01T10:00:00.000Z"
  @moduletag :tmp_dir

  # Most of the history is on disk only.
  setup %{tmp_dir: tmp_dir} do
    previous = Application.get_env(:hal_c2, :stream_hot_items)
    Application.put_env(:hal_c2, :stream_hot_items, 1)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:hal_c2, :stream_hot_items, previous),
        else: Application.delete_env(:hal_c2, :stream_hot_items)
    end)

    start_supervised!({Store, path: Path.join(tmp_dir, "store.sqlite")})
    start_supervised!(Streams)
    start_supervised!(HalC2.Shell)

    commit("source", [
      {"thread", "source",
       %{
         "s" => %{
           "id" => "source",
           "projectId" => "p1",
           "title" => "source",
           "createdAt" => @at,
           "updatedAt" => @at
         }
       }}
    ])

    :ok
  end

  test "items the thread no longer shows are marked and keep their position" do
    turn("source", 1, "completed")
    turn("source", 2, "rolled_back")
    turn("source", 3, "cancelled", "queued_turn")
    turn("source", 4, "completed")

    read = read("source", %{"limit" => 100})

    assert Enum.map(read["items"], &{&1["position"], &1["itemId"], &1["hidden"]}) == [
             {0, "u1", nil},
             {1, "a1", nil},
             {2, "u2", "rolled_back"},
             {3, "a2", "rolled_back"},
             {4, "u3", "cancelled"},
             {5, "a3", nil},
             {6, "u4", nil},
             {7, "a4", nil}
           ]

    assert read["thread"]["totalItems"] == 8
  end

  test "a fork of a run shows and counts its history once, also without its source" do
    turn("source", 1, "completed")
    turn("source", 2, "completed")
    fork("source", "fork", "r2")
    turn("fork", 3, "completed")
    fork("fork", "again", "r3")

    # The history, the fork's marker and its own turns.
    assert visible_count("fork") == 4 + 1 + 2
    assert visible_count("again") == 6 + 1

    assert shown("fork") == ["u1", "a1", "u2", "a2", :fork, "u3", "a3"]
    assert shown("again") == ["u1", "a1", "u2", "a2", "u3", "a3", :fork]

    {:ok, _} = Streams.commit("source", :thread, [{"thread", "source", %{"d" => true}}])
    fork_state = Streams.state("fork")

    assert Timeline.visible_count(fork_state, fn _ -> flunk("the source was read") end) == 7
  end

  defp turn(thread, n, status, intent \\ "turn_start") do
    commit(thread, [
      {"run", "r#{n}",
       %{"s" => %{"id" => "r#{n}", "threadId" => thread, "ordinal" => n, "status" => status}}},
      item(thread, n, "u", %{"type" => "user_message", "inputIntent" => intent}),
      item(thread, n, "a", %{"type" => "assistant_message"})
    ])
  end

  defp item(thread, n, prefix, fields) do
    {"turn-item", "#{prefix}#{n}",
     %{
       "s" =>
         Map.merge(fields, %{"id" => "#{prefix}#{n}", "threadId" => thread, "runId" => "r#{n}"})
     }}
  end

  defp fork(source, target, run) do
    :ok =
      Fork.fork(%{
        "commandId" => "fork-" <> target,
        "sourceThreadId" => source,
        "targetThreadId" => target,
        "sourcePoint" => %{"type" => "run", "runId" => run},
        "createdAt" => @at
      })
  end

  defp read(thread, args) do
    Streams.flush_shell(thread)
    _ = :sys.get_state(HalC2.Shell)

    {:ok, read} =
      Tools.run("hal_c2_thread_read", Map.put(args, "threadId", thread), %{
        row: %{"id" => nil, "projectId" => "p1"}
      })

    read
  end

  defp visible_count(thread) do
    Streams.flush_shell(thread)
    _ = :sys.get_state(HalC2.Shell)
    {"thread", row} = HalC2.Shell.row(node(), thread)
    row["visibleItemCount"]
  end

  defp shown(thread) do
    resolve = &Streams.state/1

    for item <- Timeline.visible_items(resolve.(thread), resolve),
        do: if(item["type"] == "fork", do: :fork, else: item["id"])
  end

  defp commit(thread, changes), do: {:ok, _} = Streams.commit(thread, :thread, changes)
end
