for file <- ~w(guard graph memory nodes),
    do: Code.require_file("../../../../plugins/memory/mc/#{file}.ex", __DIR__)

defmodule HalC2.MemoryForkTest do
  @moduledoc """
  What a conversation carries over from another, as the memory plugin
  (`plugins/memory/mc/memory.ex`) judges it: a fork from the one it was forked from, by
  the turns it copied and by what reached its source that no turn shows; a thread from the
  forks merged back into it, and from its own earlier conversations when a new one is
  handed them; and a delegated thread from the one that delegated it. The threads are real
  streams, and the forks and merge-backs real ones (`HalC2.Orchestration.Fork`), handed
  over as `HalC2.Orchestration.Handoff.plan/6` does; the test process is the plugin's feed.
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

  # --- a conversation handed the thread's earlier one -------------------------------------

  test "a thread handed its own transcript in a new conversation goes on with what it took in" do
    thread("switched")
    started("switched", "r1")
    called("switched", "WebFetch")
    ended("switched", 1, [call("WebFetch")])

    # Another provider, or the same one that lost the session, opens a new conversation.
    first("switched", "r2")
    assert waits("switched") =~ "it called WebFetch"

    # One handed nothing starts clean.
    started("switched", "r3")
    assert saved?("switched")

    # Handed the whole thread once more, it holds what the clean one did not.
    first("switched", "r4")
    assert waits("switched") =~ "it called WebFetch"
  end

  # Each provider keeps its own conversation with the thread (`provider-thread`).
  test "a thread that goes back to an earlier provider's conversation goes on with what that took in" do
    thread("back")
    started("back", "r1", true, "codex")
    called("back", "WebFetch")
    ended("back", 1, [call("WebFetch")])
    started("back", "r2", true, "claude")
    assert saved?("back")
    ended("back", 2)

    started("back", "r3", false, "codex")
    assert waits("back") =~ "it called WebFetch"
    started("back", "r4", false, "codex")
    assert waits("back") =~ "it called WebFetch"

    # One handed nothing starts clean, on another provider too.
    started("back", "r5", true, "codex")
    started("back", "r6", true, "claude")
    assert saved?("back")
  end

  test "a flow still reads a finished run once a new conversation is handed it, judged as that is" do
    thread("clean")
    started("clean", "r1")
    ended("clean", 1)
    first("clean", "r2")
    assert {:ok, %{"provider" => "codex", "model" => "gpt-5.4"}} = read_by_flow("clean", "r1")

    thread("outside")
    started("outside", "r1")
    called("outside", "WebFetch")
    ended("outside", 1, [call("WebFetch")])
    first("outside", "r2")
    assert {:skip, reason} = read_by_flow("outside", "r1")
    assert reason =~ "it called WebFetch"

    # One handed nothing is another conversation.
    started("clean", "r3")
    assert {:skip, reason} = read_by_flow("clean", "r1")
    assert reason =~ "has not followed this run's conversation"
  end

  test "after a restart a thread handed its own transcript is judged by the turns it ran" do
    for {name, items} <- [{"outside", [call("WebFetch")]}, {"quiet", []}] do
      thread(name)
      ended(name, 1, items)
      first(name, "r2")
    end

    assert waits("outside") =~ "it called WebFetch"
    assert saved?("quiet")
  end

  # An older version of the plugin kept nothing of what the conversation before took in.
  test "a thread an older version of the plugin followed is judged once it is handed its transcript" do
    thread("main")
    ended("main", 1, [call("WebFetch")])

    :sys.replace_state(Memory, fn state ->
      kept = %{"provider" => "codex", "model" => "gpt-5.4", "taint" => nil, "runs" => []}
      put_in(state.threads["main"], kept)
    end)

    started("main", "r2", handed: true)
    assert waits("main") =~ "it called WebFetch"
  end

  test "what no turn shows stays with a thread handed its own transcript" do
    thread("busy")
    started("busy", "r1")
    Memory.observe(%{"type" => "turn.item", "threadId" => "other", "dropped" => 1}, %{})
    ended("busy", 1)
    started("busy", "r2")
    assert saved?("busy")

    first("busy", "r3")
    assert waits("busy") =~ "the memory plugin missed some of what agents did"
  end

  # --- a fork merged back -----------------------------------------------------------------

  test "a fork that took in outside content leaves the thread it is merged back into proposing" do
    merged_target("main")
    fork("main", "fork", "r1")
    first("fork", "r2")
    called("fork", "WebFetch")
    ended("fork", 2, [call("WebFetch")])

    # Until its next turn takes the merge, the thread has nothing of the fork.
    merge_back("fork", "main")
    assert saved?("main")

    receives("main", 2)
    assert waits("main") =~ "a fork merged back into it took in outside content"

    # The next turn of the conversation still holds it; a new one handed nothing does not.
    started("main", "r3", false)
    assert waits("main") =~ "a fork merged back into it took in outside content"
    started("main", "r4")
    assert saved?("main")
  end

  test "a clean fork merged back changes nothing, after a restart too" do
    merged_target("main")
    fork("main", "fork", "r1")
    first("fork", "r2")
    ended("fork", 2)
    merge_back("fork", "main")
    receives("main", 2)
    assert saved?("main")

    ended("main", 2)
    restart()
    started("main", "r3", false)
    assert saved?("main")
  end

  test "a clean fork merged back leaves out what the thread took in since in another conversation" do
    merged_target("main")
    fork("main", "tainted", "r1")
    fork("main", "clean", "r1")
    first("clean", "r2")
    ended("clean", 2)
    first("tainted", "r2")
    called("tainted", "WebFetch")
    ended("tainted", 2, [call("WebFetch")])
    merge_back("tainted", "main")
    receives("main", 2)
    ended("main", 2)
    assert waits("main")

    started("main", "r3")
    ended("main", 3)
    merge_back("clean", "main")
    receives("main", 4)
    assert saved?("main")
  end

  test "a merge-back is judged after a restart as it was before, by the fork's own turns" do
    merged_target("main")
    fork("main", "fork", "r1")
    ended("fork", 2, [call("WebFetch")])
    merge_back("fork", "main")
    ended("main", 2)
    received("main", "r2")

    started("main", "r3", false)
    assert waits("main") =~ "a fork merged back into it took in outside content"

    # What it passed to the threads it delegated stays past its own new conversation.
    restart()
    thread("child", "main")
    started("child", "c1")
    started("main", "r4")
    assert saved?("main")
    assert waits("child") =~ "the thread that delegated it took in outside content"
  end

  test "a merge-back from a fork that is deleted, moved, running or tainted unseen counts" do
    away = %{"mc" => "elsewhere@host", "label" => "Elsewhere"}

    for {name, change} <- [
          {"deleted", {"thread", "deleted-fork", %{"s" => %{"deletedAt" => @at}}}},
          {"moved", {"thread", "moved-fork", %{"s" => %{"movedTo" => away}}}},
          {"running", {"run", "r3", %{"s" => run("r3", 3, "running")}}}
        ] do
      merged_target(name)
      fork(name, name <> "-fork", "r1")
      first(name <> "-fork", "r2")
      ended(name <> "-fork", 2)
      merge_back(name <> "-fork", name)
      commit(name <> "-fork", [change])
      receives(name, 2)
      assert waits(name) =~ "the memory plugin cannot judge a fork merged back into it"
    end

    merged_target("missed")
    fork("missed", "missed-fork", "r1")
    first("missed-fork", "r2")
    Memory.observe(%{"type" => "turn.item", "threadId" => "other", "dropped" => 1}, %{})
    ended("missed-fork", 2)
    merge_back("missed-fork", "missed")
    # A new conversation of its own does not take back what the fork handed over.
    started("missed-fork", "r3")
    started("missed", "r2")
    assert saved?("missed")
    ended("missed", 2)
    receives("missed", 3)
    assert waits("missed") =~ "a fork merged back into it took in outside content"
  end

  test "a merge-back reaches a fork taken after it, not one taken before" do
    merged_target("main")
    fork("main", "fork", "r1")
    ended("fork", 2, [call("WebFetch")])
    merge_back("fork", "main")
    ended("main", 2)
    received("main", "r2")
    fork("main", "before", "r1")
    fork("main", "after", "r2")

    # The plugin follows none of them, as after a restart.
    first("before", "b1")
    assert saved?("before")
    first("after", "a1")
    assert waits("after") =~ "the conversation it was forked from took in outside content"
  end

  test "a fork of a fork that was merged back into it carries that on to the first" do
    merged_target("main")
    fork("main", "fork", "r1")
    ended("fork", 2)
    fork("fork", "inner", "r2")
    ended("inner", 3, [call("WebFetch")])
    merge_back("inner", "fork")
    ended("fork", 3)
    received("fork", "r3")
    merge_back("fork", "main")
    receives("main", 2)
    assert waits("main") =~ "a fork merged back into it took in outside content"
  end

  # An older version of the plugin followed the thread through the turn that received the
  # merge-back, clean, and kept nothing of it.
  test "a merge-back an older version of the plugin did not judge is judged at the next turn" do
    for {name, items} <- [{"tainted", [call("WebFetch")]}, {"clean", []}] do
      merged_target(name)
      fork(name, name <> "-fork", "r1")
      ended(name <> "-fork", 2, items)
      # The thread's own earlier turns are no part of what a merge-back brings.
      ended(name, 1, [call("WebFetch")])
      merge_back(name <> "-fork", name)
      ended(name, 2)
      received(name, "r2")
    end

    :sys.replace_state(Memory, fn state ->
      kept = Map.new(state.threads, fn {id, thread} -> {id, Map.delete(thread, "merged")} end)
      %{state | threads: kept}
    end)

    for name <- ["tainted", "clean"], do: started(name, "r3", false)
    assert waits("tainted") =~ "a fork merged back into it took in outside content"
    assert saved?("clean")
  end

  # --- a thread delegated by a conversation that is over ------------------------------------

  test "a delegated thread first heard of after its delegator's new conversation still waits" do
    thread("lead")
    thread("child", "lead")
    started("lead", "r1")
    called("lead", "WebFetch")
    ended("lead", 1, [call("WebFetch")])

    # The child was asked from the conversation that is over; its start arrives only now.
    started("lead", "r2")
    assert saved?("lead")
    started("child", "c1")
    assert waits("child") =~ "the thread that delegated it took in outside content"
  end

  test "a fork of a thread the plugin missed events of proposes after its new conversation too" do
    thread("source")
    started("source", "r1")
    Memory.observe(%{"type" => "turn.item", "threadId" => "other", "dropped" => 1}, %{})
    ended("source", 1)
    started("source", "r2")
    fork("source", "fork", "r1")
    first("fork", "f1")
    assert waits("fork") =~ "the conversation it was forked from took in outside content"

    # Nor does what a turn shows since stand in for what none does.
    called("source", "WebFetch")
    ended("source", 2, [call("WebFetch")])
    started("source", "r3")
    fork("source", "later", "r1")
    first("later", "l1")
    assert waits("later") =~ "the conversation it was forked from took in outside content"
  end

  test "a conversation that goes on from an imported history waits, one handed nothing does not" do
    thread("imported")
    commit("imported", [{"thread", "imported", %{"s" => %{"historyOrigin" => "v1_import"}}}])
    handed("imported", "r1", "manual_context")
    started("imported", "r1", handed: true)
    assert waits("imported") =~ "the memory plugin cannot read the history it was imported with"

    started("imported", "r2")
    assert saved?("imported")

    # Nor can the plugin tell what one it does not follow asked of a thread.
    thread("unheard")
    commit("unheard", [{"thread", "unheard", %{"s" => %{"historyOrigin" => "v1_import"}}}])
    thread("child", "unheard")
    fork("child", "fork", ended_run("child"))
    first("fork", "f1")
    assert waits("fork") =~ "the conversation it was forked from took in outside content"
  end

  # --- a thread rewound since it reached another --------------------------------------------

  test "a fork rewound after it was merged back still counts once the plugin restarted" do
    # Whichever of the two the plugin hears of first.
    for first <- ["main", "fork"] do
      {main, fork} = {first <> "-main", first <> "-fork"}
      merged_target(main)
      fork(main, fork, "r1")
      first(fork, "r2")
      called(fork, "WebFetch")
      ended(fork, 2, [call("WebFetch")])
      merge_back(fork, main)
      receives(main, 2)
      ended(main, 2)
      rewind(fork, 2)
      restart()

      if first == "fork" do
        started(fork, "r3", false)
        # Its own conversation no longer has what the rewind dropped.
        assert saved?(fork)
        started(fork, "r4")
        started(fork, "r5", handed: true)
        assert saved?(fork)
      end

      started(main, "r3", false)
      assert waits(main) =~ "a fork merged back into it took in outside content"
    end
  end

  test "a fork deleted after it was merged back still counts once the plugin restarted" do
    merged_target("main")
    fork("main", "fork", "r1")
    ended("fork", 2)
    merge_back("fork", "main")
    receives("main", 2)
    ended("main", 2)
    delete("fork")
    restart()
    started("main", "r3", false)
    assert waits("main") =~ "the memory plugin cannot judge a fork merged back into it"
  end

  test "a thread rewound after it delegated still counts once the plugin restarted" do
    for first <- ["lead", "child"] do
      {lead, child} = {first <> "-lead", first <> "-child"}
      thread(lead)
      thread(child, lead)
      ended(lead, 1, [call("WebFetch")])
      ended(child, 1)
      fork(child, child <> "-fork", "r1")
      rewind(lead, 1)
      restart()

      if first == "child", do: started(child, "r2", false)
      started(lead, "r2", false)
      assert saved?(lead)
      if first == "lead", do: started(child, "r2", false)

      assert waits(child) =~ "the thread that delegated it took in outside content"
      first(child <> "-fork", "f1")
      assert waits(child <> "-fork") =~ "the conversation it was forked from took in"
    end

    # A fork of its child is judged by it too while the plugin follows neither.
    fork("lead-child", "late", "r1")
    restart()
    first("late", "f1")
    assert waits("late") =~ "the conversation it was forked from took in outside content"
  end

  test "a rewound thread an older version of the plugin judged is judged again at its next turn" do
    for new? <- [false, true] do
      {lead, child} = {"lead-#{new?}", "child-#{new?}"}
      thread(lead)
      thread(child, lead)
      ended(lead, 1, [call("WebFetch")])
      rewind(lead, 1)
      started(lead, "r2")

      # What the older version kept says nothing of merge-backs or dropped turns.
      :sys.replace_state(Memory, fn state ->
        update_in(state.threads[lead], &Map.drop(&1, ~w(merged dropped passed)))
      end)

      started(lead, "r3", new?)
      assert saved?(lead)
      first(child, "c1")
      assert waits(child) =~ "the thread that delegated it took in outside content"
    end
  end

  test "a fork keeps what it copied of a source rewound since" do
    thread("source")
    ended("source", 1)
    ended("source", 2, [call("WebFetch")])
    fork("source", "fork", "r2")
    rewind("source", 2)
    first("fork", "f1")
    assert waits("fork") =~ "it called WebFetch"
  end

  test "a fork keeps what was merged back into a source rewound since" do
    merged_target("main")
    fork("main", "inner", "r1")
    ended("inner", 2, [call("WebFetch")])
    merge_back("inner", "main")
    ended("main", 2)
    received("main", "r2")
    fork("main", "fork", "r2")
    rewind("main", 2)
    restart()
    first("fork", "f1")
    assert waits("fork") =~ "the conversation it was forked from took in outside content"
  end

  # Regression (review of #4119): the merge-back counted for the thread itself still.
  test "a merge-back a rewind dropped counts for the threads it had reached, not its own" do
    for new <- [false, [handed: true], true] do
      {main, fork, child} = {"m-#{inspect(new)}", "f-#{inspect(new)}", "c-#{inspect(new)}"}
      merged_target(main)
      thread(child, main)
      fork(main, fork, "r1")
      ended(fork, 2, [call("WebFetch")])
      merge_back(fork, main)
      ended(main, 2)
      received(main, "r2")
      rewind(main, 2)
      restart()

      started(main, "r3", new)
      assert saved?(main)
      started(child, "c1")
      assert waits(child) =~ "the thread that delegated it took in outside content"
    end
  end

  test "a turn dropped before a fork was taken reaches neither the fork nor what it is merged into" do
    merged_target("main")
    ended("main", 2, [call("WebFetch")])
    rewind("main", 2)
    ended("main", 3)
    fork("main", "fork", "r3")
    fork("fork", "again", "r3")
    ended("again", 4)
    merge_back("again", "fork")
    ended("fork", 4)
    received("fork", "r4")
    thread("child", "fork")
    restart()

    started("fork", "r5", false)
    assert saved?("fork")
    started("child", "c1")
    assert saved?("child")
    merge_back("fork", "main")
    receives("main", 4)
    assert saved?("main")
  end

  test "a fork waits for events missed of a source first heard calling outside after them" do
    thread("late")
    ended("late", 1)
    dropped = %{"type" => "turn.item", "threadId" => "other", "dropped" => 1, "waiting" => 2}
    Memory.observe(dropped, %{})
    called("late", "WebFetch")
    started("late", "r2", false)
    fork("late", "late-fork", "r1")
    first("late-fork", "f1")
    assert waits("late-fork") =~ "the conversation it was forked from took in outside"
  end

  test "a fork waits for events missed of a source that had already called outside" do
    dropped = %{"type" => "turn.item", "threadId" => "other", "dropped" => 1}

    for {name, unsure} <- [{"followed", false}, {"starting", true}] do
      thread(name)
      started(name, "r1")
      ended(name, 1)
      fork(name, name <> "-before", "r1")
      started(name, "r2", false)
      called(name, "WebFetch")
      # The call is left to the turns a fork copied: this one has none of it.
      first(name <> "-before", "b1")
      assert saved?(name <> "-before")

      # A start still waiting behind the dropped events may have been sent before them.
      Memory.observe(if(unsure, do: Map.put(dropped, "waiting", 1), else: dropped), %{})
      started(name, "r3", false)
      fork(name, name <> "-fork", "r1")
      first(name <> "-fork", "f1")
      assert waits(name <> "-fork") =~ "the conversation it was forked from took in outside"

      # Its own new conversation does not make what was missed known.
      started(name, "r4")
      assert saved?(name)
      fork(name, name <> "-later", "r1")
      first(name <> "-later", "l1")
      assert waits(name <> "-later") =~ "the conversation it was forked from took in outside"
    end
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

  defp ended_run(thread) do
    ended(thread, 1)
    "r1"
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

  # A turn whose provider opens a new conversation and is handed the thread's transcript:
  # a fork's first on a provider that cannot fork the source's conversation, or a
  # thread's on another provider or one that lost its session.
  defp first(thread, run) do
    handed(thread, run)
    started(thread, run, handed: true)
  end

  defp handed(thread, run, strategy \\ "full_thread_summary") do
    handoff = %{"id" => "h-" <> run, "targetRunId" => run, "strategy" => strategy}
    commit(thread, [{"context-handoff", "h-" <> run, %{"s" => handoff}}])
  end

  # A thread with an ended turn, whose conversation the plugin follows, to fork.
  defp merged_target(name) do
    thread(name)
    started(name, "r1")
    ended(name, 1)
  end

  defp merge_back(fork, target) do
    :ok =
      Fork.merge_back(%{
        "commandId" => "merge-" <> fork,
        "sourceThreadId" => fork,
        "targetThreadId" => target,
        "sourcePoint" => %{"type" => "latest_stable"},
        "createdAt" => @at
      })
  end

  # Turn `n` of the thread's conversation starts, taking the merge-back that waits.
  defp receives(thread, n) do
    commit(thread, [{"run", "r#{n}", %{"s" => run("r#{n}", n, "running")}}])
    received(thread, "r#{n}")
    started(thread, "r#{n}", false)
  end

  # Run `run` took the merge-back that waits, as a run's plan records it.
  defp received(thread, run) do
    [transfer] =
      thread
      |> Streams.state()
      |> HalC2.StreamState.list("context-transfer")
      |> Enum.filter(&(&1["type"] == "merge_back" and &1["status"] == "pending"))

    taken = %{"status" => "consumed", "targetRunId" => run, "consumedAt" => @at}
    handoff = %{"id" => "m-" <> run, "targetRunId" => run, "strategy" => "fork_delta_summary"}

    commit(thread, [
      {"context-transfer", transfer["id"], %{"s" => taken}},
      {"context-handoff", "m-" <> run, %{"s" => handoff}}
    ])
  end

  # Turn `n` of the thread as a rewind past it leaves it: its items stay in the store.
  defp rewind(thread, n) do
    dropped = Map.put(run("r#{n}", n, "rolled_back"), "completedAt", @at)
    commit(thread, [{"run", "r#{n}", %{"s" => dropped}}])
  end

  defp restart do
    :ok = stop_supervised(Memory)
    start_supervised!({Memory, %{}})
  end

  defp commit(thread, changes), do: {:ok, _} = Streams.commit(thread, :thread, changes)

  # --- the feed and the agent --------------------------------------------------------------

  # The start of a run: of a new conversation handed nothing, or `handed: true` the
  # thread's transcript; or, with false, of a turn that goes on in the last one of
  # `instance`.
  defp started(thread, run, new \\ true, instance \\ "codex") do
    :ok =
      Memory.observe(
        %{
          "type" => "turn.started",
          "threadId" => thread,
          "runId" => run,
          "provider" => "codex",
          "model" => "gpt-5.4",
          "instanceId" => instance,
          "newConversation" => new != false,
          "handedHistory" => new == [handed: true]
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

  # Whether `memory.extract` may read the run (`Memory.inspect_thread/2`).
  defp read_by_flow(thread, run),
    do: GenServer.call(Memory, {:inspect_thread, thread, run, :ok})

  defp write(thread) do
    entity = "e#{System.unique_integer([:positive])}"
    change = %{"entities" => [%{"name" => entity, "observations" => ["Issues JWTs"]}]}
    {:ok, input, 0} = Memory.Graph.check("create", change)
    by = %{"threadId" => thread, "threadTitle" => thread}
    GenServer.call(Memory, {:write, thread, :ok, "user", "You", "create", input, by})
  end
end
