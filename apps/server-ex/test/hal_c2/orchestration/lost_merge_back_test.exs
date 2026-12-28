defmodule HalC2.Orchestration.LostMergeBackTest do
  @moduledoc """
  Merging a fork back (`HalC2.Orchestration.Fork`) into a thread whose run took an earlier
  merge and never got it to its agent (hal-c2#4201). The run is planned for real
  (`HalC2.Orchestration.Handoff.plan/6`); no agent runs.
  """
  use ExUnit.Case, async: false

  alias HalC2.{Patch, StreamState, Streams}
  alias HalC2.Orchestration.{Fork, Handoff}

  @at "2026-10-01T10:00:00.000Z"
  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
    start_supervised!(Streams)

    commit("parent", [
      {"thread", %{"id" => "parent", "title" => "Parent", "lineage" => %{}}}
      | turn("parent", 1, "completed")
    ])

    for fork <- ["one", "two"] do
      :ok = fork("parent", fork, 1)
      commit(fork, turn(fork, 2, "completed"))
    end

    :ok
  end

  test "a newer merge supersedes a lost one, and brings what that was to bring" do
    :ok = merge_back("one", "first")
    assert ended(2, "failed", %{"unsent" => true}) =~ "asked in one 2"

    commit("one", turn("one", 3, "completed"))
    :ok = merge_back("one", "second")

    assert [%{"status" => "superseded", "error" => error}, %{"status" => "pending"} = second] =
             merges()

    assert error == "Superseded by merge-back transfer #{second["id"]}."

    context = ended(3, "completed")
    for text <- ["asked in one 2", "asked in one 3"], do: assert(count(context, text) == 1)

    # What an agent got is not brought again by the merge after it.
    commit("one", turn("one", 4, "completed"))
    :ok = merge_back("one", "third")
    context = ended(4, "completed")
    assert context =~ "asked in one 4"
    refute context =~ "asked in one 3"
  end

  test "another fork is refused until a message brought the lost merge along" do
    :ok = merge_back("one", "first")
    ended(2, "interrupted", %{"unsent" => true})

    assert {:error, "Thread parent already has pending context from another fork."} =
             merge_back("two", "other")

    assert ended(3, "completed") =~ "asked in one 2"
    assert :ok = merge_back("two", "other")
  end

  test "a fork of the thread is handed what was merged into the runs it copied" do
    :ok = merge_back("one", "first")
    ended(2, "completed")
    :ok = merge_back("two", "second")
    ended(3, "completed")

    :ok = fork("parent", "again", 2)
    context = plan("again", 3, "po").context
    assert count(context, "asked in one 2") == 1
    refute context =~ "asked in two 2"
  end

  # Run `n` of the parent takes what waits and ends as said: what its agent was handed.
  defp ended(n, status, fields \\ %{}) do
    plan = plan("parent", n, "pt")
    {:ok, _} = Streams.commit("parent", :thread, plan.changes)
    commit("parent", turn("parent", n, status, fields))
    commit("parent", [{"provider-thread", conversation(n)}])
    plan.context || ""
  end

  defp plan(thread, n, owner) do
    state = Streams.state(thread)
    ids = %{driver: "codex", run: "run-#{n}", thread: thread, provider_thread: owner}
    message = %{text: "Go on", attachments: []}
    Handoff.plan(state, StreamState.get(state, "provider-thread")[owner], ids, n, @at, message)
  end

  defp conversation(n),
    do: %{
      "id" => "pt",
      "driver" => "codex",
      "nativeThreadRef" => %{"driver" => "codex", "nativeId" => "native"},
      "lastRunOrdinal" => n
    }

  defp turn(thread, n, status, fields \\ %{}) do
    run = %{
      "id" => "run-#{n}",
      "threadId" => thread,
      "ordinal" => n,
      "status" => status,
      "driver" => "codex",
      "providerThreadId" => "pt",
      "startedAt" => @at
    }

    message = %{
      "id" => "message-#{n}",
      "runId" => "run-#{n}",
      "role" => "user",
      "text" => "asked in #{thread} #{n}",
      "createdAt" => @at
    }

    [{"run", Map.merge(run, fields)}, {"message", message}]
  end

  defp fork(source, target, n) do
    Fork.fork(%{
      "commandId" => "fork-#{target}",
      "sourceThreadId" => source,
      "targetThreadId" => target,
      "sourcePoint" => %{"type" => "run", "runId" => "run-#{n}"},
      "createdAt" => @at
    })
  end

  defp merge_back(fork, id) do
    Fork.merge_back(%{
      "commandId" => id,
      "sourceThreadId" => fork,
      "targetThreadId" => "parent",
      "sourcePoint" => %{"type" => "latest_stable"},
      "createdAt" => @at
    })
  end

  defp merges do
    for %{"type" => "merge_back"} = transfer <-
          StreamState.list(Streams.state("parent"), "context-transfer"),
        do: transfer
  end

  defp commit(thread, rows) do
    changes = for {kind, entity} <- rows, do: {kind, entity["id"], Patch.diff(nil, entity)}
    {:ok, _} = Streams.commit(thread, :thread, changes)
  end

  defp count(text, part), do: length(String.split(text, part)) - 1
end
