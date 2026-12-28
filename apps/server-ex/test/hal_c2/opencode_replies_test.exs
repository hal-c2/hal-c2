defmodule HalC2.Acp.OpencodeRepliesTest do
  # OpenCode 1 keeps a background subagent running after the turn that launched it, and
  # replies in the thread's own session once it has finished (hal-c2#3324). ACP sends that
  # reply and says nothing of its end, or of the subagent's: the server's events do.
  use ExUnit.Case, async: false

  import HalC2.Test.OpencodeBackground
  import HalC2.Test.Shell, only: [sh: 1]

  alias HalC2.Acp.OpenCode.{Activity, Replies}
  alias HalC2.Acp.ThreadRuntime
  alias HalC2.{Orchestration, StreamState}
  alias HalC2.Test.Env

  @script Path.expand("../support/fake_acp_scripted.py", __DIR__)
  @model %{"instanceId" => "opencode", "model" => "fake/one"}
  @tid "opencode-replies-thread"
  @parent "opencode-replies-parent"

  describe "Activity" do
    test "tells of the thread's own session only when OpenCode set it to work itself" do
      assert changes([launch("Started.")]) == [{:busy, "ses_child"}]

      assert changes([child_ends("ok"), wakes("ok"), replied("Reply.")], ["ses_child"]) ==
               [
                 {:idle, "ses_child", :completed},
                 {:woken, "msg_result"},
                 {:idle, "ROOT", :completed}
               ]
    end

    test "a result the session gets while it works wakes nothing later" do
      absorbed = [status("ROOT", "busy"), wakes("ok"), rest("ROOT")]
      assert changes(absorbed ++ [status("ROOT", "busy"), rest("ROOT")]) == []
    end

    test "a session ends once, by the error it met last" do
      aborted = %{"name" => "MessageAbortedError"}
      full = %{"name" => "ContextOverflowError"}
      broke = %{"name" => "APIError", "data" => %{"message" => "Broke."}}

      for {error, outcome} <- [
            {aborted, :interrupted},
            {full, :completed},
            {broke, {:failed, broke}}
          ] do
        assert changes([child_ends("", error), rest("ses_child")], ["ses_child"]) ==
                 [{:idle, "ses_child", outcome}]
      end
    end

    test "a session that retries still works" do
      assert changes([status("ses_child", "retry"), status("ses_child", "busy")]) ==
               [{:busy, "ses_child"}]
    end

    test "events of no known shape change nothing" do
      for event <- [
            %{"type" => "session.status"},
            %{"type" => "session.status", "properties" => %{"sessionID" => "ROOT"}},
            %{"type" => "session.error", "properties" => %{"error" => %{"name" => "APIError"}}},
            %{"type" => "message.part.updated", "properties" => %{"part" => %{"type" => "text"}}}
          ],
          do: assert(Activity.heard(%Activity{}, event, "ROOT") == {nil, %Activity{}})
    end
  end

  describe "Replies" do
    test "text ACP sent is not shown again, and what it sends late is a repeat" do
      {:show, reply, replies} =
        %Replies{}
        |> Replies.keep(text("Hel"))
        |> Replies.woken("msg_result", "m1")
        |> Replies.keep(text("lo"))
        |> Replies.begin("m1")

      assert reply.kept == [text("Hel"), text("lo")]
      replies = Replies.seen(replies, text(" the"))

      {:update, late} = text("re.")

      assert {:show, [^late], replies} =
               Replies.ended(replies, {:completed, %{id: "r1", text: "Hello there."}})

      assert Replies.repeat?(replies, late)
    end

    test "one that ended before its run is whole, and what ACP sends of it later a repeat" do
      {:kept, replies} =
        %Replies{}
        |> Replies.woken("msg_result", "m1")
        |> Replies.keep(text("Hello"))
        |> Replies.ended({:completed, %{id: "r1", text: "Hello there."}})

      {:update, late} = text(" there.")
      {:none, replies} = Replies.begin(replies, "another turn")
      assert Replies.repeat?(replies, late)
      assert {:show, %{kept: kept}, _} = Replies.begin(replies, "m1")
      assert kept == [text("Hello"), text(" there.")]
    end

    test "text of messages without an id is left as ACP sent it" do
      {:update, update} = text("Hello")
      kept = {:update, Map.delete(update, "messageId")}
      replies = %Replies{} |> Replies.woken("msg_result", "m1") |> Replies.keep(kept)
      {:show, _, replies} = Replies.begin(replies, "m1")

      assert {:show, [], _} =
               Replies.ended(replies, {:completed, %{id: "r1", text: "Hello there."}})
    end

    test "one that is dropped waits no longer, and leaves nothing to the next" do
      ask = {:permission, 7, %{}}
      one = %Replies{} |> Replies.woken("msg_one", "m1") |> Replies.keep(text("One"))
      assert Replies.running?(one)
      assert {[7], replies} = one |> Replies.keep(ask) |> Replies.drop("m1")
      refute Replies.running?(replies)

      {:kept, replies} =
        replies
        |> Replies.keep(text(" more"))
        |> Replies.ended({:completed, %{id: "r1", text: "One more."}})

      {:update, late} = text(".")
      assert Replies.repeat?(replies, late)
      replies = Replies.woken(replies, "msg_two", "m2")
      assert {:show, %{message: "msg_two", kept: []}, replies} = Replies.begin(replies, "m2")
      # Another's is left alone.
      assert Replies.drop(replies, "m1") == {[], replies}
    end

    test "nothing is left of another session's" do
      replies = Replies.of(%Replies{}, :one) |> Replies.woken("msg_result", "m1")
      assert Replies.of(replies, :one) == replies
      assert {:none, _} = replies |> Replies.of(:two) |> Replies.begin("m1")
    end
  end

  describe "a thread whose background subagent finishes" do
    @describetag :tmp_dir
    setup :thread

    test "shows the reply in a run of its own, though ACP is behind its end", %{fake: fake} do
      configure(fake, [
        launch("Started."),
        %{"waitFile" => "child"},
        child_ends("CHILD_OK"),
        wakes("CHILD_OK"),
        said("The subagent "),
        replied("The subagent says OK."),
        %{"waitFile" => "late"},
        said("says OK.")
      ])

      prompt("m1", "go")
      assert ended(1) == "completed"
      assert [%{"status" => "running"}] = subagents()

      File.write!(Path.join(fake, "child"), "")
      assert ended(2) == "completed"
      File.write!(Path.join(fake, "late"), "")

      assert [%{"status" => "completed", "result" => "CHILD_OK"}] = subagents()
      assert texts() == ["Started.", "The subagent says OK."]
      assert [_only_the_users] = prompts(fake)

      [_, wake] = runs()
      attempt = Enum.find(list("run-attempt"), &(&1["id"] == wake["activeAttemptId"]))
      turn = Enum.find(list("provider-turn"), &(&1["id"] == attempt["providerTurnId"]))
      assert turn["nativeTurnRef"]["nativeId"] == "msg_result"
    end

    test "a stop ends the run that shows the reply", %{fake: fake} do
      configure(fake, [
        launch("Started."),
        child_ends("CHILD_OK"),
        wakes("CHILD_OK"),
        said("Working on"),
        %{"waitCancel" => true},
        failed("ROOT", %{"name" => "MessageAbortedError"}),
        rest("ROOT")
      ])

      prompt("m1", "go")
      await(fn -> match?([_, %{"status" => "running"}], runs()) end)
      [_, run] = runs()

      {:ok, _} =
        Orchestration.dispatch(%{
          "type" => "run.interrupt",
          "threadId" => @tid,
          "runId" => run["id"]
        })

      assert ended(2) == "interrupted"
    end

    test "a reply that fails fails its run", %{fake: fake} do
      error = %{"name" => "APIError", "data" => %{"message" => "The model broke."}}

      configure(fake, [
        launch("Started."),
        child_ends("CHILD_OK"),
        wakes("CHILD_OK"),
        failed("ROOT", error),
        rest("ROOT")
      ])

      prompt("m1", "go")
      assert ended(2) == "failed"
      assert [_, %{"failure" => "The model broke."}] = runs()
    end

    test "a subagent whose session is stopped or fails ends so", %{fake: fake} do
      for {name, status} <- [{"MessageAbortedError", "interrupted"}, {"APIError", "failed"}] do
        configure(fake, [launch("Started.", name), child_ends("", %{"name" => name})])
        prompt(name, "go")
        await(fn -> Enum.any?(subagents(), &(&1["status"] == status)) end)
      end
    end

    test "one that ended while the events were not followed ends too", %{fake: fake} do
      configure(fake, [
        launch("Started."),
        %{"waitFile" => "child"},
        %{"hangUp" => true},
        child_ends("CHILD_OK")
      ])

      prompt("m1", "go")
      assert ended(1) == "completed"
      File.write!(Path.join(fake, "child"), "")
      await(fn -> match?([%{"status" => "completed"}], subagents()) end)
    end

    test "the caller of a delegated thread hears the reply", %{fake: fake} do
      delegated()

      configure(fake, [
        launch("Started."),
        child_ends("CHILD_OK"),
        wakes("CHILD_OK"),
        said("The subagent says OK."),
        replied("The subagent says OK.")
      ])

      prompt("m1", "go")
      assert %{"status" => "completed", "result" => result} = await(&settled/0)
      assert result =~ "The subagent says OK."
    end

    # Nothing else tells the caller while the agent's process lives.
    test "the caller of a delegated thread hears of an end whose reply was missed",
         %{fake: fake} do
      for {steps, name} <- [
            {[%{"hangUp" => true}, child_ends("CHILD_OK")], "the end was missed too"},
            {[child_ends("CHILD_OK"), %{"hangUp" => true}], "the end was heard"}
          ] do
        delegated()
        configure(fake, [launch("Started."), %{"waitFile" => name}, steps])
        before = length(runs())
        prompt(name, "go")
        assert ended(before + 1) == "completed"
        assert settled() == nil
        File.write!(Path.join(fake, name), "")
        assert %{"status" => "completed"} = await(&settled/0)
      end
    end

    # The MC asks which sessions work once the events are followed again.
    test "one launched while that is being answered runs on", %{fake: fake} do
      configure(fake, [
        %{"followed" => true},
        %{"slowStatus" => "answer"},
        %{"hangUp" => true},
        launch("Started."),
        %{"waitFile" => "child"},
        child_ends("CHILD_OK")
      ])

      prompt("m1", "go")
      assert ended(1) == "completed"
      File.write!(Path.join(fake, "answer"), "")
      File.write!(Path.join(fake, "child"), "")
      await(fn -> match?([%{"status" => "completed"}], subagents()) end)
      assert [%{"result" => "CHILD_OK"}] = subagents()
    end

    test "one that ends before its launch is told ends with it", %{fake: fake} do
      configure(fake, [
        call("task-1"),
        %{"waitFile" => "told"},
        launched("task-1"),
        %{"text" => "Started."}
      ])

      prompt("m1", "go")
      await(fn -> subagents() != [] end)
      said = %{id: "msg_child", text: "CHILD_OK"}
      send(runtime(), {:opencode_asks, conn(), {:idle, child(), :completed, said}})
      File.write!(Path.join(fake, "told"), "")
      assert ended(1) == "completed"
      assert [%{"status" => "completed", "result" => "CHILD_OK"}] = subagents()
    end

    # OpenCode reads a prompt that comes while it replies in the same loop.
    test "a turn of the user's that starts first shows the reply", %{fake: fake} do
      configure(fake, [launch("Started."), child_ends("CHILD_OK")], [said("Both answers.")])

      prompt("m1", "go")
      await(fn -> match?([%{"status" => "completed"}], subagents()) end)
      assert ended(1) == "completed"

      woken = {:opencode_asks, conn(), {:woken, "msg_result"}}
      held(woken, fn -> prompt("m2", "next") end)

      assert ended(3) == "completed"
      assert [_, %{"userMessageId" => "m2", "status" => "completed"}, _wake] = runs()
      assert texts() == ["Started.", "Both answers."]
      assert length(prompts(fake)) == 2
    end

    test "what a reply asks before its run started is answered in it", %{fake: fake} do
      configure(fake, [launch("Started."), child_ends("CHILD_OK")])
      prompt("m1", "go")
      await(fn -> match?([%{"status" => "completed"}], subagents()) end)
      assert ended(1) == "completed"
      ask = {:request, 900, "session/request_permission", permission()}

      send(runtime(), {:json_rpc, conn(), ask})
      send(runtime(), {:opencode_asks, conn(), {:woken, "msg_result"}})
      send(runtime(), {:json_rpc, conn(), put_elem(ask, 1, 901)})
      await(fn -> match?([_, %{"status" => "running"}], runs()) end)

      reply = %{id: "msg_reply", text: "Done."}
      send(runtime(), {:opencode_asks, conn(), {:idle, session(), :completed, reply}})
      assert ended(2) == "completed"
      assert texts() == ["Started.", "Done."]

      prompt("m2", "next")
      assert ended(3) == "completed"
      assert [%{"outcome" => "cancelled"}] = answer(fake, 900)
      assert [%{"outcome" => "selected", "optionId" => "once"}] = answer(fake, 901)
    end
  end

  describe "a reply whose run never starts" do
    @describetag :tmp_dir
    setup :thread

    setup %{fake: fake} do
      configure(fake, [launch("Started."), child_ends("CHILD_OK")], [%{"waitFile" => "go on"}])
      prompt("m1", "go")
      await(fn -> match?([%{"status" => "completed"}], subagents()) end)
      assert ended(1) == "completed"
      :ok
    end

    test "waits no longer once its queued run is cancelled", %{fake: fake} do
      held({:opencode_asks, conn(), {:woken, "msg_result"}}, fn -> prompt("m2", "next") end)
      await(fn -> match?([_, _, %{"status" => "queued"}], runs()) end)
      assert [%{joined: true}] = waiting()

      {:ok, _} =
        Orchestration.dispatch(%{
          "type" => "queued-run.cancel",
          "threadId" => @tid,
          "runId" => List.last(runs())["id"]
        })

      assert waiting() == []
      File.write!(Path.join(fake, "go on"), "")
      assert ended(2) == "completed"
    end

    test "waits no longer once its wake is dropped", %{fake: fake} do
      Env.put_app(:wake_hook, {__MODULE__, :take_wake, [self(), {:error, "refused"}]})
      Env.put_app(:wake_pause, {__MODULE__, :no_pause, []})
      replies_and_asks()
      :ok = Orchestration.Wake.drain()

      assert waiting() == []
      goes_on(fake)
    end

    # As when its provider was turned off, or its checkout failed.
    test "waits no longer once that run ended before its provider heard of it", %{fake: fake} do
      Env.put_app(:wake_hook, {__MODULE__, :take_wake, [self(), {:ok, %{}}]})
      replies_and_asks()
      assert_receive {:wake, %{"messageId" => id}}, 10_000
      at = DateTime.to_iso8601(DateTime.utc_now())
      run = %{"id" => "never", "threadId" => @tid, "ordinal" => 2, "userMessageId" => id}

      commit(@tid, [
        {"run", "never", Map.merge(run, %{"status" => "failed", "completedAt" => at})}
      ])

      goes_on(fake)
      assert waiting() == []
    end
  end

  def take_wake(test, answer, command) do
    send(test, {:wake, command})
    answer
  end

  def no_pause(_attempt), do: 0

  # The agent replies unasked, and asks for a permission in it.
  defp replies_and_asks do
    send(runtime(), {:opencode_asks, conn(), {:woken, "msg_result"}})
    ask = {:request, 900, "session/request_permission", permission()}
    send(runtime(), {:json_rpc, conn(), ask})
    assert [_] = waiting()
  end

  # The user's next turn is its own, and what the agent asked has its answer.
  defp goes_on(fake) do
    File.write!(Path.join(fake, "go on"), "")
    before = length(runs())
    prompt("m2", "next")
    assert ended(before + 1) == "completed"
    assert [%{"outcome" => "cancelled"}] = answer(fake, 900)
  end

  defp waiting, do: :sys.get_state(runtime()).replies.waiting

  # A runtime of the version before this one, upgraded in place, begins with no replies.
  test "a runtime from before takes up replies" do
    {:ok, state} = ThreadRuntime.init(@tid)
    old = state |> Map.drop([:replies, :early_ends]) |> Map.put(:v, 28)
    assert ThreadRuntime.code_change(nil, old, nil) == {:ok, state}
  end

  defp text(text) do
    {:update,
     %{
       "sessionUpdate" => "agent_message_chunk",
       "messageId" => "r1",
       "content" => %{"type" => "text", "text" => text}
     }}
  end

  # What `Activity` tells of the events in `steps`, of a thread whose session is ROOT.
  defp changes(steps, busy \\ []) do
    events =
      for %{"event" => type, "properties" => properties} <- List.flatten(steps),
          do: %{"type" => type, "properties" => properties}

    {changes, _} =
      Enum.map_reduce(events, Activity.listed(%Activity{}, busy, "ROOT"), fn event, activity ->
        Activity.heard(activity, event, "ROOT")
      end)

    Enum.reject(changes, &is_nil/1)
  end

  # --- the thread ----------------------------------------------------------------

  defp thread(%{tmp_dir: dir}) do
    work = Path.join(dir, "work")
    File.mkdir_p!(work)

    {_, 0} =
      System.cmd("git", ~w(init -q -b main), cd: work, env: [{"GIT_CONFIG_GLOBAL", "/dev/null"}])

    Env.put_app(:home, dir)
    Env.put_app(:settings_check_ms, nil)
    Env.put_app(:opencode_asks_pause_ms, 20)

    start_supervised!(HalC2.Settings)
    start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
    start_supervised!(HalC2.Streams)
    start_supervised!(HalC2.Shell)
    start_supervised!(Orchestration.TurnWatch)
    start_supervised!(Orchestration.Wake)
    start_supervised!(HalC2.Mcp)

    for registry <- [HalC2.Codex, HalC2.Claude, HalC2.Acp, HalC2.Pi] do
      name = Module.concat(registry, Registry)
      start_supervised!({Registry, keys: :unique, name: name}, id: name)
    end

    start_supervised!({DynamicSupervisor, name: HalC2.Codex.Supervisor, strategy: :one_for_one})
    start_supervised!(HalC2.Acp.UrlAuth)

    HalC2.Acp.forget("opencode")
    on_exit(fn -> HalC2.Acp.forget("opencode") end)

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.create",
        "threadId" => @tid,
        "projectId" => "project-1",
        "title" => "OpenCode",
        "modelSelection" => @model,
        "runtimeMode" => "full-access",
        "interactionMode" => "default",
        "worktreePath" => work
      })

    :ok = HalC2.Streams.subscribe(@tid, self(), nil)
    {:ok, fake: install(dir)}
  end

  defp install(dir) do
    fake = Path.join(dir, "fake-opencode")
    File.mkdir_p!(fake)
    bin = Path.join(fake, "opencode")
    script = "#!/bin/sh\nexport FAKE_DIR=#{sh(fake)}\nexec python3 -u #{sh(@script)} \"$@\"\n"
    File.write!(bin, script)
    File.chmod!(bin, 0o755)
    HalC2.PersistentTerm.put({HalC2.Acp, "opencode", :loading}, true)

    {:ok, _} =
      HalC2.Settings.put(
        %{"providers" => %{"opencode" => %{"enabled" => true, "binaryPath" => bin}}},
        elem(HalC2.Settings.get(), 1)
      )

    fake
  end

  # The agent's `steps` in a turn, and in that of the prompt "next".
  defp configure(fake, steps, next \\ [%{"text" => "Next."}]) do
    turns = [
      %{"match" => "next", "steps" => List.flatten(next)},
      %{"steps" => List.flatten(steps)}
    ]

    config = %{"version" => "1.19.0", "turns" => turns}
    File.write!(Path.join(fake, "config.json"), JSON.encode!(config))
  end

  # What came meanwhile waits for the runtime, `message` before the start of a run.
  defp held(message, start) do
    pid = runtime()
    :ok = :sys.suspend(pid)
    send(pid, message)
    before = length(runs())
    task = Task.async(start)
    await(fn -> length(runs()) > before end)
    :ok = :sys.resume(pid)
    Task.await(task)
  end

  defp permission do
    %{
      "sessionId" => session(),
      "toolCall" => %{"toolCallId" => "call-1", "title" => "bash", "kind" => "execute"},
      "options" => [
        %{"optionId" => "once", "name" => "Allow once", "kind" => "allow_once"},
        %{"optionId" => "reject", "name" => "Reject", "kind" => "reject_once"}
      ]
    }
  end

  defp prompt(id, text) do
    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "message.dispatch",
        "threadId" => @tid,
        "messageId" => id,
        "text" => text,
        "attachments" => [],
        "modelSelection" => @model,
        "dispatchMode" => %{"type" => "start_immediately"}
      })
  end

  # How the thread's `n`th run ended.
  defp ended(n) do
    await(fn ->
      status = (Enum.at(runs(), n - 1) || %{})["status"]
      if status in ~w(completed interrupted failed), do: status
    end)
  end

  defp runs, do: Enum.sort_by(list("run"), & &1["ordinal"])
  defp subagents, do: list("subagent")

  defp texts do
    list("turn-item")
    |> Enum.filter(&(&1["type"] == "assistant_message"))
    |> Enum.sort_by(& &1["ordinal"])
    |> Enum.map(& &1["text"])
  end

  # Makes the thread one that a running task of another delegated to.
  defp delegated do
    at = DateTime.to_iso8601(DateTime.utc_now())
    open = %{"threadId" => @parent, "status" => "running", "startedAt" => at}

    task =
      Map.merge(open, %{
        "id" => "task",
        "origin" => "app_owned",
        "runId" => "parent-run",
        "childThreadId" => @tid,
        "title" => "Task",
        "completionWake" => "always",
        "completionDelivery" => %{"state" => "pending", "observedByRunId" => nil}
      })

    commit(@parent, [
      {"thread", @parent, %{"id" => @parent, "projectId" => "project-1"}},
      {"run", "parent-run", Map.merge(open, %{"id" => "parent-run", "ordinal" => 1})},
      {"subagent", "task", task},
      {"node", "task", Map.put(open, "id", "task")}
    ])

    lineage = %{"relationshipToParent" => "subagent", "parentThreadId" => @parent}
    commit(@tid, [{"thread", @tid, %{"lineage" => lineage}}])
    :ok = HalC2.Streams.subscribe(@parent, self(), nil)
  end

  defp commit(id, entities) do
    changes = for {kind, eid, s} <- entities, do: {kind, eid, %{"s" => s}}
    {:ok, _} = HalC2.Streams.commit(id, :thread, changes)
  end

  # The task the thread was delegated, once it has ended.
  defp settled do
    task = StreamState.get(HalC2.Streams.state(@parent), "subagent")["task"]
    if task["status"] != "running", do: task
  end

  # What the MC answered the agent's request `id`.
  defp answer(fake, id) do
    for line <- File.stream!(Path.join(fake, "log.jsonl")),
        %{"recv" => %{"id" => ^id, "result" => result}} <- [JSON.decode!(line)],
        do: result["outcome"]
  end

  # The prompts the agent got.
  defp prompts(fake) do
    for line <- File.stream!(Path.join(fake, "log.jsonl")),
        %{"recv" => %{"method" => "session/prompt"} = prompt} <- [JSON.decode!(line)],
        do: prompt
  end

  defp runtime do
    [{pid, _}] = Registry.lookup(HalC2.Acp.Registry, @tid)
    pid
  end

  defp conn, do: :sys.get_state(runtime()).conn
  defp session, do: :sys.get_state(runtime()).session_id

  defp list(type),
    do: StreamState.list(HalC2.Streams.Server.state(HalC2.Streams.ensure(@tid)), type)

  defp await(fun) do
    fun.() ||
      receive do
        {:hal_c2_stream, _, _} -> await(fun)
      after
        10_000 -> flunk("timed out")
      end
  end
end
