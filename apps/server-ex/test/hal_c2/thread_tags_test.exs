defmodule HalC2.ThreadTagsTest do
  # Tags on threads (`HalC2.Orchestration.Tags`): the command, its bounds, and what copies
  # or rebuilds a thread.
  use ExUnit.Case, async: false

  alias HalC2.Orchestration
  alias HalC2.Orchestration.Tags
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    context =
      %{mc: Mc.start(dir), clients: %{}, projects: %{}, threads: %{}}
      |> World.create_project("shop")
      |> World.create_thread("Plan")
      |> World.add_run("Plan", "completed")

    %{context: context}
  end

  defp tag(context, title, tag, tagged \\ true) do
    Orchestration.dispatch(%{
      "type" => "thread.tag.set",
      "threadId" => World.thread_id(context, title),
      "tag" => tag,
      "tagged" => tagged
    })
  end

  defp tags(context, title), do: World.thread(context, title)["tags"]
  defp patch(context, title, fields), do: World.patch_thread(context, title, fields)

  test "a tag is trimmed, kept once and taken off, and a repeat writes nothing", %{
    context: context
  } do
    seq = fn -> HalC2.Streams.state(World.thread_id(context, "Plan")).seq end

    assert {:ok, _} = tag(context, "Plan", " demo ")
    assert {:ok, _} = tag(context, "Plan", "Demo")
    assert tags(context, "Plan") == ["demo", "Demo"]
    at = seq.()

    assert {:ok, _} = tag(context, "Plan", "demo")
    assert {:ok, _} = tag(context, "Plan", "other", false)
    assert {tags(context, "Plan"), seq.()} == {["demo", "Demo"], at}

    assert {:ok, _} = tag(context, "Plan", "demo", false)
    assert {:ok, _} = tag(context, "Plan", "Demo", false)
    assert tags(context, "Plan") == []
    :ok = HalC2.Streams.flush_shell(World.thread_id(context, "Plan"))
    :ok = GenServer.call(HalC2.Shell, :sync)
    refute Map.has_key?(World.row(context, "Plan"), "tags")
  end

  test "a tag has a length and a thread a number of them, and no refusal names either", %{
    context: context
  } do
    long = String.duplicate("s", 65)

    for bad <- [
          "",
          "  ",
          "se\ncret",
          "se\u2028cret",
          "se\u2029cret",
          long,
          String.duplicate("🔒", 33)
        ] do
      assert {:error, message} = tag(context, "Plan", bad)
      refute message =~ "Plan"
      refute String.trim(bad) != "" and message =~ bad
    end

    assert {:error, _} = tag(context, "Plan", 3)
    assert {:error, _} = tag(context, "Plan", "demo", nil)
    for n <- 1..31, do: assert({:ok, _} = tag(context, "Plan", "t#{n}"))
    assert {:ok, _} = tag(context, "Plan", String.duplicate("s", 64))
    assert {:error, "A thread can have at most 32 tags."} = tag(context, "Plan", "secret")
    assert {:ok, _} = tag(context, "Plan", "t1")

    # What an import or another version left over the bounds can still be taken off.
    patch(context, "Plan", %{"tags" => [long, 3]})
    assert {:ok, _} = tag(context, "Plan", long, false)
    assert tags(context, "Plan") == []
  end

  test "a thread that is leaving is not named when its tag is refused", %{context: context} do
    patch(context, "Plan", %{"moving" => %{"id" => "m", "label" => "Laptop"}})
    assert {:error, "The thread is moving to Laptop." <> _} = tag(context, "Plan", "demo")
    patch(context, "Plan", %{"moving" => nil, "movedTo" => %{"label" => "Laptop"}})
    assert {:error, "The thread has moved to Laptop."} = tag(context, "Plan", "demo")
  end

  test "an archived thread takes a tag", %{context: context} do
    id = World.thread_id(context, "Plan")
    {:ok, _} = Orchestration.dispatch(%{"type" => "thread.archive", "threadId" => id})
    assert {:ok, _} = tag(context, "Plan", "demo")
    assert tags(context, "Plan") == ["demo"]
  end

  test "a side chat has no copy to outlive its thread's tag; a fork of one has them", %{
    context: context
  } do
    {:ok, _} = tag(context, "Plan", "demo")
    context = World.fork_thread(context, "Plan", "Aside", %{"sideChat" => true})
    assert tags(context, "Aside") == nil

    # A client hides it by its own, which its thread's row says, and by no other.
    named = fn ->
      for title <- ["Aside", "Plan"],
          do: :ok = HalC2.Streams.flush_shell(World.thread_id(context, title))

      :ok = GenServer.call(HalC2.Shell, :sync)
      assert [%{"title" => "Aside"} = aside] = World.row(context, "Plan")["sideChats"]
      aside["tags"]
    end

    assert named.() == nil
    {:ok, _} = tag(context, "Aside", "own")
    assert named.() == ["own"]
    context = context |> World.add_run("Aside", "completed") |> World.fork_thread("Aside", "Fork")
    assert tags(context, "Fork") == ["own", "demo"]
  end

  test "a fork of a hidden thread's subagent is hidden with it" do
    lineage = %{"parentThreadId" => "a", "relationshipToParent" => "subagent"}
    threads = %{"a" => %{"tags" => ["demo"], "lineage" => %{lineage | "parentThreadId" => "b"}}}
    threads = Map.put(threads, "b", %{"tags" => ["top", "demo"], "lineage" => lineage})

    state = fn id ->
      %HalC2.StreamState{entities: %{"thread" => Map.take(threads, [id])}}
    end

    # The two name each other, as no thread should.
    assert Tags.forked(%{"lineage" => lineage}, state) == ["demo", "top"]
    assert Tags.forked(%{"lineage" => %{lineage | "parentThreadId" => "gone"}}, state) == []
    fork = %{"tags" => ["own"], "lineage" => %{lineage | "relationshipToParent" => "fork"}}
    assert Tags.forked(fork, state) == ["own"]
  end

  test "what is no tag goes alone from the hidden tags" do
    assert Tags.hidden(["demo", 3, " demo ", "", nil, "x"]) == ["demo", "x"]
    assert Tags.hidden("demo") == []
  end
end
