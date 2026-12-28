defmodule HalC2.CodexFileChangeTest do
  # What a Codex file change keeps: its files' diffs, and the lines they add and remove.
  use ExUnit.Case, async: false

  alias HalC2.StreamState
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  @moduletag :tmp_dir
  @thread "Cart"
  @child "native-child-1"

  setup %{tmp_dir: dir} do
    context =
      %{mc: Mc.start(dir), clients: %{}, projects: %{}, threads: %{}}
      |> World.create_project("shop")
      |> then(&World.put_client(&1, World.client(&1)))
      |> World.fake_providers()
      |> World.launch_on(@thread, "codex", "wait for me")

    World.await_running(context, @thread)

    {_, runtime} =
      World.await_runtime(
        context,
        @thread,
        fn -> World.codex_runtime_pid(context, @thread) end,
        fn _ ->
          runtime = World.codex_runtime(context, @thread)
          if match?({_, %{turn: %{native_turn_id: id}}} when is_binary(id), runtime), do: runtime
        end
      )

    native = %{"threadId" => runtime.native_thread_id, "turnId" => runtime.turn.native_turn_id}
    %{world: context, native: native}
  end

  defp edit(path, diff), do: change("update", path, diff)

  defp change(kind, path, diff),
    do: %{"path" => path, "kind" => %{"type" => kind}, "diff" => diff}

  defp report(%{world: world, native: native}, event, changes, status \\ "completed") do
    item = %{"type" => "fileChange", "id" => "patch", "changes" => changes}
    item = if event == "completed", do: Map.put(item, "status", status), else: item
    World.codex_notify(world, @thread, "item/#{event}", Map.put(native, "item", item))
    {pid, runtime} = World.codex_runtime(world, @thread)
    :ok = GenServer.call(pid, :settle)
    runtime
  end

  defp kept(%{world: world}), do: world |> World.state(@thread) |> kept()

  defp kept(state) do
    [item] = for %{"type" => "file_change"} = i <- StreamState.list(state, "turn-item"), do: i
    item
  end

  defp counts(item), do: Map.take(item, ~w(additions deletions))

  for {what, changes, added, removed} <- [
        {"an edit", [{"update", "a.ts", "@@ -1,2 +1,3 @@\n a\n-b\n+c\n+d\n"}], 2, 1},
        {"a new file", [{"add", "a.ts", "one\ntwo\n"}], 2, 0},
        {"a deleted file", [{"delete", "a.ts", "one\ntwo\nthree"}], 0, 3},
        {"several files",
         [
           {"update", "a.ts", "@@ -1 +1 @@\n-a\n+b\n@@ -9 +9,2 @@\n i\n+j\n"},
           {"add", "b.ts", "one\ntwo\n"},
           {"delete", "c.ts", "gone\n"}
         ], 4, 2}
      ] do
    test "#{what} is counted from its diff", context do
      changes =
        for {kind, path, diff} <- unquote(Macro.escape(changes)), do: change(kind, path, diff)

      report(context, "completed", changes)

      assert counts(kept(context)) ==
               %{"additions" => unquote(added), "deletions" => unquote(removed)}
    end
  end

  test "a diff that is no patch is kept without counts", context do
    report(context, "completed", [edit("a.ts", "@@ -1,9 +1,9 @@\n-a\n+b\n")])

    item = kept(context)
    assert item["diffStr"] =~ "+++ b/a.ts\n@@ -1,9 +1,9 @@\n-a\n+b\n"
    assert counts(item) == %{}
  end

  describe "a change's end replaces what its start said" do
    setup context do
      report(context, "started", [edit("a.ts", "@@ -1 +1 @@\n-a\n+b\n")])
      assert counts(kept(context)) == %{"additions" => 1, "deletions" => 1}
      :ok
    end

    test "with the counts of its own diff", context do
      report(context, "completed", [edit("a.ts", "@@ -1 +1,3 @@\n-a\n+b\n+c\n+d\n")])
      assert counts(kept(context)) == %{"additions" => 3, "deletions" => 1}
    end

    test "with none when its own diff is no patch", context do
      report(context, "completed", [edit("a.ts", "@@ -1,9 +1,9 @@\n-x\n+y\n")])
      item = kept(context)
      assert item["diffStr"] =~ "+y"
      assert counts(item) == %{}
    end

    test "unless it names no files", context do
      report(context, "completed", [])
      item = kept(context)
      assert item["status"] == "completed"
      assert item["diffStr"] =~ "+b"
      assert counts(item) == %{"additions" => 1, "deletions" => 1}
    end
  end

  test "a subagent's change is counted, and told again it has the counts of its last diff",
       context do
    child = subagent(context)

    for {diff, counts} <- [
          {"@@ -1 +1,2 @@\n-a\n+b\n+c\n", %{"additions" => 2, "deletions" => 1}},
          {"@@ -1,9 +1,9 @@\n-a\n+b\n", %{}}
        ] do
      %{subagents: %{@child => %{sub: sub}}} = report(child, "completed", [edit("a.ts", diff)])
      item = sub.child |> HalC2.Streams.state() |> kept()
      assert item["diffStr"] =~ diff
      assert counts(item) == counts
    end
  end

  test "a subagent's change that was not made does not show as made", context do
    child = subagent(context)

    for {told, shown} <- [{"failed", "failed"}, {"declined", "cancelled"}] do
      change = edit("a.ts", "@@ -1 +1 @@\n-a\n+b\n")

      %{subagents: %{@child => %{sub: sub}}} = report(child, "completed", [change], told)

      assert %{"status" => ^shown} = sub.child |> HalC2.Streams.state() |> kept()
    end
  end

  # The turn starts a subagent, whose reports then come from its own thread.
  defp subagent(context) do
    World.codex_notify(
      context.world,
      @thread,
      "item/started",
      Map.put(context.native, "item", %{
        "type" => "collabAgentToolCall",
        "id" => "collab-1",
        "tool" => "spawnAgent",
        "prompt" => "Fix the cart",
        "receiverThreadIds" => [@child],
        "status" => "completed",
        "agentsStates" => %{@child => %{"status" => "running"}}
      })
    )

    %{context | native: %{"threadId" => @child, "turnId" => "native-child-turn-1"}}
  end
end
