for file <- ~w(guard graph memory nodes),
    do: Code.require_file("../../../../plugins/memory/mc/#{file}.ex", __DIR__)

defmodule HalC2.MemoryForkTest do
  @moduledoc """
  What a fork carries over from the conversation it was forked from, as the memory plugin
  (`plugins/memory/mc/memory.ex`) judges it: by the turns it copied, and by what reached
  its source that no turn shows. The threads are real streams and the forks real forks
  (`HalC2.Orchestration.Fork`); the test process is the plugin's feed.
  """
  use ExUnit.Case, async: false

  alias HalC2.{Store, Streams}
  alias HalC2.Orchestration.Fork
  alias HalC2Plugins.Memory

  @at "2026-12-01T10:00:00.000Z"
  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    Application.put_env(:hal_c2, :home, dir)
    File.write!(Path.join(dir, "config.json"), "{}")

    start_supervised!(HalC2.Settings)
    start_supervised!({Store, path: Path.join(dir, "hal-c2.sqlite")})
    start_supervised!(Streams)

    {settings, version} = HalC2.Settings.get()
    memory = %{"enabled" => true, "granted" => ["turns:observe"], "settings" => %{}}
    settings = Map.put(settings, "plugins", %{"memory" => memory})
    {:ok, _} = HalC2.Settings.put(settings, version, :host)

    start_supervised!({Memory, %{}})
    :ok
  end

  test "a fork is judged by the turns it copied, not by what its source called since" do
    thread("source")
    started("source", "r1")
    ended("source", 1)
    fork("source", "before", "r1")

    started("source", "r2", false)
    called("source", "WebFetch")
    ended("source", 2, [call("WebFetch")])
    fork("source", "after", "r2")

    first("before", "b1")
    first("after", "a1")
    assert saved?("before")
    assert waits("after") =~ "it called WebFetch"

    # A provider that forks its own conversation starts no new one.
    fork("source", "native", "r2")
    started("native", "n1", false)
    assert waits("native") =~ "it called WebFetch"
  end

  test "a fork of a conversation a provider's own subagent worked in proposes" do
    thread("source")
    started("source", "r1")
    ended("source", 1, [%{"type" => "subagent", "origin" => "provider_native"}])
    fork("source", "fork", "r1")

    # The copy says so too, though it has none of the source's subagents.
    assert {:ok, [%{"subagents" => true}]} = HalC2.Plugins.Host.history("memory", "fork")

    first("fork", "f1")
    assert waits("fork") =~ "a subagent worked in it"
  end

  test "a fork of a conversation the plugin missed events of proposes, and so does its own fork" do
    thread("source")
    started("source", "r1")
    Memory.observe(%{"type" => "turn.item", "threadId" => "other", "dropped" => 1}, %{})
    ended("source", 1)
    fork("source", "fork", "r1")
    first("fork", "f1")
    assert waits("fork") =~ "the conversation it was forked from took in outside content"

    ended("fork", 2)
    fork("fork", "again", "r2")
    first("again", "g1")
    assert waits("again") =~ "the conversation it was forked from took in outside content"
  end

  test "a fork of a delegated thread proposes once its delegator took in outside content" do
    thread("parent")
    thread("source", "parent")
    started("parent", "p1")
    started("source", "r1")
    ended("source", 1)
    fork("source", "clean", "r1")
    first("clean", "c1")
    assert saved?("clean")

    called("parent", "WebFetch")
    fork("source", "fork", "r1")
    first("fork", "f1")
    assert waits("fork") =~ "the conversation it was forked from took in outside content"

    # What its source was asked stays with the source through its own new conversation.
    started("source", "r2")
    fork("source", "later", "r1")
    first("later", "l1")
    assert waits("later") =~ "the conversation it was forked from"
  end

  test "after a restart a fork is judged by the turns of the thread that delegated its source" do
    thread("parent")
    thread("source", "parent")
    ended("parent", 1, [call("WebFetch")])
    ended("source", 1)
    fork("source", "fork", "r1")
    first("fork", "f1")
    assert waits("fork") =~ "the conversation it was forked from took in outside content"

    thread("quiet")
    thread("child", "quiet")
    ended("quiet", 1)
    ended("child", 1)
    fork("child", "free", "r1")
    first("free", "f2")
    assert saved?("free")
  end

  test "after a restart a fork waits for what the plugin has heard of its source's delegator since" do
    thread("parent")
    thread("source", "parent")
    ended("source", 1)
    fork("source", "before", "r1")
    fork("source", "after", "r1")

    # The source has run no turn since the restart, so the plugin does not follow it.
    started("parent", "p1")
    first("before", "b1")
    assert saved?("before")

    called("parent", "WebFetch")
    first("after", "a1")
    assert waits("after") =~ "the conversation it was forked from took in outside content"
  end

  test "a fork waits when the thread that delegated its source is running unheard, or is gone" do
    thread("parent")
    thread("source", "parent")
    commit("parent", [{"run", "p1", %{"s" => run("p1", 1, "running")}}])
    ended("source", 1)
    fork("source", "fork", "r1")
    first("fork", "f1")
    assert waits("fork") =~ "cannot tell what reached the conversation it was forked from"

    delete("parent")
    fork("source", "again", "r1")
    first("again", "g1")
    assert waits("again") =~ "cannot tell what reached the conversation it was forked from"
  end

  test "a fork whose source was deleted or moved to another machine before it ran proposes" do
    for {name, change} <- [
          {"deleted", %{"deletedAt" => @at}},
          {"moved", %{"movedTo" => %{"mc" => "elsewhere@host", "label" => "Elsewhere"}}}
        ] do
      thread(name)
      started(name, "r1")
      ended(name, 1)
      fork(name, "fork-" <> name, "r1")
      commit(name, [{"thread", name, %{"s" => change}}])
      first("fork-" <> name, "f-" <> name)

      assert waits("fork-" <> name) =~
               "the conversation it was forked from is no longer here to judge"
    end
  end

  test "a fork's own new conversation, handed nothing, writes straight to memory" do
    thread("source")
    started("source", "r1")
    called("source", "WebFetch")
    ended("source", 1, [call("WebFetch")])
    fork("source", "fork", "r1")
    first("fork", "f1")
    assert waits("fork")

    # Handed the conversation once more, as after its provider lost the session.
    first("fork", "f2")
    assert waits("fork")

    started("fork", "f3")
    assert saved?("fork")
    started("fork", "f4", false)
    assert saved?("fork")
  end

  test "a new conversation of a fork the plugin did not follow still waits for the threads it delegated" do
    thread("source")
    ended("source", 1, [call("WebFetch")])
    fork("source", "fork", "r1")
    thread("child", "fork")
    started("child", "c1")

    # Its own writes start afresh, but what it carried over reached its child.
    started("fork", "f1")
    assert waits("child") =~ "the thread that delegated it took in outside content"
  end

  # The plugin's state crosses an upgrade of the MC in place: a version from before forks
  # were judged followed one as a new conversation, clean, and kept no source.
  test "a fork an older version of the plugin followed as clean is judged at its next turn" do
    thread("source")
    ended("source", 1, [call("WebFetch")])
    fork("source", "fork", "r1")

    :sys.replace_state(Memory, fn state ->
      run = %{"runId" => "f1", "provider" => "codex", "model" => "gpt-5.4"}
      kept = %{"provider" => "codex", "model" => "gpt-5.4", "taint" => nil, "runs" => [run]}
      put_in(state.threads["fork"], kept)
    end)

    started("fork", "f2", false)
    assert waits("fork") =~ "it called WebFetch"

    assert %{"runs" => [%{"runId" => "f2"}, %{"runId" => "f1"}], "fork" => "source"} =
             :sys.get_state(Memory).threads["fork"]
  end

  # --- threads ---------------------------------------------------------------------------

  defp thread(id, delegator \\ nil) do
    lineage = %{
      "rootThreadId" => delegator || id,
      "parentThreadId" => delegator,
      "relationshipToParent" => if(delegator, do: "subagent")
    }

    fields = %{"id" => id, "projectId" => "p1", "title" => id, "lineage" => lineage}
    commit(id, [{"thread", id, %{"s" => Map.merge(fields, times())}}])
  end

  defp times, do: %{"createdAt" => @at, "updatedAt" => @at}
  defp delete(id), do: commit(id, [{"thread", id, %{"s" => %{"deletedAt" => @at}}}])

  # Run `r<n>` of the thread, ended, with `items`.
  defp ended(thread, n, items \\ []) do
    run = "r#{n}"

    items =
      for {item, i} <- Enum.with_index(items, 1) do
        id = "#{thread}-#{run}-#{i}"
        own = %{"id" => id, "threadId" => thread, "runId" => run, "ordinal" => i}
        {"turn-item", id, %{"s" => Map.merge(item, own)}}
      end

    commit(thread, [{"run", run, %{"s" => run(run, n, "completed")}} | items])
  end

  defp run(id, ordinal, status), do: %{"id" => id, "ordinal" => ordinal, "status" => status}
  defp call(tool), do: %{"type" => "dynamic_tool_call", "toolName" => tool}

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

  # A fork's first turn, on a provider that cannot fork the source's conversation: a new
  # one, handed the transcript.
  defp first(fork, run) do
    handed(fork, run)
    started(fork, run)
  end

  # The run's provider is handed the thread's conversation as a transcript.
  defp handed(thread, run) do
    handoff = %{"id" => "h-" <> run, "targetRunId" => run, "strategy" => "full_thread_summary"}
    commit(thread, [{"context-handoff", "h-" <> run, %{"s" => handoff}}])
  end

  defp commit(thread, changes), do: {:ok, _} = Streams.commit(thread, :thread, changes)

  # --- the feed and the agent --------------------------------------------------------------

  defp started(thread, run, new? \\ true) do
    :ok =
      Memory.observe(
        %{
          "type" => "turn.started",
          "threadId" => thread,
          "runId" => run,
          "provider" => "codex",
          "model" => "gpt-5.4",
          "newConversation" => new?
        },
        %{}
      )
  end

  defp called(thread, tool),
    do: :ok = Memory.observe(%{"type" => "turn.item", "threadId" => thread, "tool" => tool}, %{})

  defp saved?(thread), do: match?({:ok, %{"created" => [_]}}, write(thread))

  # Why what the thread's agent writes waits for the user.
  defp waits(thread) do
    assert {:ok, %{"pending" => _, "message" => message}} = write(thread)
    message
  end

  defp write(thread) do
    entity = "e#{System.unique_integer([:positive])}"
    change = %{"entities" => [%{"name" => entity, "observations" => ["Issues JWTs"]}]}
    {:ok, input, 0} = Memory.Graph.check("create", change)
    by = %{"threadId" => thread, "threadTitle" => thread}
    GenServer.call(Memory, {:write, thread, :ok, "user", "You", "create", input, by})
  end
end
