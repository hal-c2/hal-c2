defmodule HalC2.HiddenTextTest do
  @moduledoc """
  What a thread took back (a rolled-back turn, a message cancelled in the queue) stays
  out of what is written about the thread.
  """
  use ExUnit.Case, async: false

  alias HalC2.{Orchestration, Space, StreamState, Streams}
  alias HalC2.Orchestration.Fork
  alias HalC2.Space.Schedule

  @at "2026-12-01T10:00:00.000Z"
  @fake_text Path.expand("../support/fake_text_cli.py", __DIR__)
  @moduletag :tmp_dir

  # Most of the history is on disk only.
  setup %{tmp_dir: tmp_dir} do
    put_env(:stream_hot_items, 1)
    put_env(:home, tmp_dir)
    put_env(:text_codex_command, @fake_text)
    put_env(:text_claude_command, @fake_text)

    log = Path.join(tmp_dir, "text-calls.jsonl")
    System.put_env("FAKE_TEXT_LOG", log)
    on_exit(fn -> System.delete_env("FAKE_TEXT_LOG") end)

    start_supervised!({HalC2.Store, path: Path.join(tmp_dir, "store.sqlite")})
    start_supervised!(Streams)
    start_supervised!(HalC2.Shell)
    start_supervised!(HalC2.Settings)

    thread("source", tmp_dir)
    turn("source", 1, "rolled_back")
    turn("source", 2, "cancelled", "queued_turn")
    turn("source", 3, "completed")

    thread("gone", tmp_dir)
    turn("gone", 1, "rolled_back")
    turn("gone", 2, "cancelled", "queued_turn")

    %{log: log, dir: tmp_dir}
  end

  test "a regenerated title is written from what the thread shows", %{log: log} do
    regenerate("source")
    assert_shown(prompts(log))
  end

  test "a regenerated title of a thread that shows nothing asks no writer", %{log: log} do
    regenerate("gone")
    assert prompts(log) == ""
  end

  test "a fork's regenerated title leaves out what its copy took back", %{log: log, dir: dir} do
    :ok =
      Fork.fork(%{
        "commandId" => "fork-1",
        "sourceThreadId" => "source",
        "targetThreadId" => "fork",
        "sourcePoint" => %{"type" => "run", "runId" => "r3"},
        "createdAt" => @at
      })

    thread_row("fork", dir, %{"forkedFrom" => forked_from("fork")})
    regenerate("fork")
    assert_shown(prompts(log))
  end

  test "a page made from a thread is written from what the thread shows", %{log: log} do
    {:ok, space} = Space.create("Work")
    Space.create_page_from_thread(space["id"], "source")
    assert_shown(prompts(log))

    assert {:error, :invalid, "The thread has nothing to summarise yet."} =
             Space.create_page_from_thread(space["id"], "gone")
  end

  test "a scheduled page's recent threads are what those threads show", %{log: log} do
    {:ok, space} = Space.create("Work")
    {:ok, page} = Space.create_page(space["id"], "Status")

    Schedule.run(%{
      "page" => %{"spaceId" => space["id"], "pageId" => page["id"]},
      "prompt" => "Summarise"
    })

    assert_shown(prompts(log))
  end

  test "a thread that shows no message has none to take a title from" do
    assert {:error, "invalid_request", "The thread has no message to take a title from."} =
             HalC2.Mcp.Tools.Threads.run(
               "hal_c2_thread_update",
               %{"action" => "regenerate_title", "threadId" => "gone"},
               caller()
             )
  end

  describe "a delegated result is acknowledged by reading the answer it holds" do
    test "not by reading an answer the child took back", %{dir: dir} do
      answered_child(dir, "answer 1")
      turn("child", 2, "rolled_back")

      read("child", %{"afterPosition" => 2, "limit" => 1})
      assert delivery() == "pending"

      read("child", %{"afterPosition" => 0, "limit" => 1})
      assert delivery() == "acknowledged"
    end

    test "not when the child took that answer back since", %{dir: dir} do
      answered_child(dir, "answer 1")
      turn("child", 1, "rolled_back")
      turn("child", 2, "completed")

      read("child", %{})
      assert delivery() == "pending"
    end

    test "not by reading an answer that has no text", %{dir: dir} do
      answered_child(dir, "answer 1")

      commit("child", [{"message", "ma1", %{"u" => ["text"]}}])

      assert %{"items" => [%{"type" => "assistant_message", "text" => ""}]} =
               read("child", %{"afterPosition" => 0, "limit" => 1})

      assert delivery() == "pending"
    end

    test "with what the MC adds to the answer around it", %{dir: dir} do
      answered_child(
        dir,
        "Requested model a; the provider reported running b.\n\nIt failed.\n\n" <>
          "Last assistant message before the task failed:\nanswer 1\n\n" <>
          "Pull requests handed to you to watch: owner/repo#1."
      )

      read("child", %{})
      assert delivery() == "acknowledged"
    end
  end

  # A child that answered "answer 1", and its parent's finished task holding `result`.
  defp answered_child(dir, result) do
    thread("parent", dir)
    thread("child", dir)
    turn("child", 1, "completed")

    commit("parent", [
      {"subagent", "task",
       %{
         "s" => %{
           "id" => "task",
           "threadId" => "parent",
           "origin" => "app_owned",
           "childThreadId" => "child",
           "status" => "completed",
           "result" => result,
           "completionDelivery" => %{"state" => "pending", "observedByRunId" => nil}
         }
       }}
    ])
  end

  defp delivery,
    do:
      StreamState.get(Streams.state("parent"), "subagent")["task"]["completionDelivery"]["state"]

  defp read(thread_id, args) do
    Streams.flush_shell(thread_id)
    _ = :sys.get_state(HalC2.Shell)

    {:ok, read} =
      HalC2.Mcp.Tools.run("hal_c2_thread_read", Map.put(args, "threadId", thread_id), %{
        row: %{"id" => "parent", "projectId" => "p1"}
      })

    read
  end

  defp assert_shown(prompt) do
    assert prompt =~ "question 3"
    assert prompt =~ "answer 3"

    for taken_back <- ["question 1", "answer 1", "question 2"],
        do: refute(prompt =~ taken_back)
  end

  # Every prompt the fake writer was handed so far.
  defp prompts(log) do
    case File.read(log) do
      {:ok, text} ->
        text |> String.split("\n", trim: true) |> Enum.map_join("\n", &JSON.decode!(&1)["prompt"])

      {:error, :enoent} ->
        ""
    end
  end

  # Asks for a new title and waits until the request is settled.
  defp regenerate(thread_id) do
    :ok = Streams.watch(thread_id, self())

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.metadata.update",
        "commandId" => "regenerate-" <> thread_id,
        "threadId" => thread_id,
        "regenerateTitle" => true
      })

    settled(thread_id)
  end

  defp settled(thread_id) do
    if StreamState.get(Streams.state(thread_id), "thread")[thread_id]["titleRegeneration"] do
      receive do
        {:hal_c2_stream, ^thread_id, _} -> settled(thread_id)
      after
        HalC2.Test.Wait.ms() -> flunk("the title request was never settled")
      end
    end
  end

  defp caller, do: %{row: %{"id" => nil, "projectId" => "p1"}}

  defp thread(id, dir), do: thread_row(id, dir, %{})

  defp thread_row(id, dir, extra) do
    row =
      Map.merge(extra, %{
        "id" => id,
        "projectId" => "p1",
        "title" => id,
        "worktreePath" => dir,
        "createdAt" => @at,
        "updatedAt" => DateTime.to_iso8601(DateTime.utc_now())
      })

    commit(id, [{"thread", id, %{"s" => row}}])
    Streams.flush_shell(id)
    _ = :sys.get_state(HalC2.Shell)
  end

  defp forked_from(id), do: StreamState.get(Streams.state(id), "thread")[id]["forkedFrom"]

  # Turn `n` asked "question n" and, unless it never started, was answered "answer n".
  defp turn(thread, n, status, intent \\ "turn_start") do
    answered = if status == "cancelled", do: [], else: [{"a", "assistant", "answer #{n}"}]

    said =
      for {prefix, role, text} <- [{"u", "user", "question #{n}"} | answered],
          change <- said(thread, n, "#{prefix}#{n}", role, text, intent),
          do: change

    commit(thread, [
      {"run", "r#{n}",
       %{"s" => %{"id" => "r#{n}", "threadId" => thread, "ordinal" => n, "status" => status}}}
      | said
    ])
  end

  defp said(thread, n, id, role, text, intent) do
    message = %{
      "id" => "m#{id}",
      "threadId" => thread,
      "runId" => "r#{n}",
      "role" => role,
      "text" => text,
      "streaming" => false
    }

    item = %{
      "id" => id,
      "threadId" => thread,
      "runId" => "r#{n}",
      "type" => "#{role}_message",
      "inputIntent" => intent,
      "messageId" => "m#{id}"
    }

    [{"message", "m#{id}", %{"s" => message}}, {"turn-item", id, %{"s" => item}}]
  end

  defp commit(thread, changes), do: {:ok, _} = Streams.commit(thread, :thread, changes)

  defp put_env(key, value) do
    previous = Application.fetch_env(:hal_c2, key)
    Application.put_env(:hal_c2, key, value)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:hal_c2, key, value)
        :error -> Application.delete_env(:hal_c2, key)
      end
    end)
  end
end
