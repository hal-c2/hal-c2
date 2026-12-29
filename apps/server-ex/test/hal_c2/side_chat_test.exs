defmodule HalC2.SideChatTest do
  # A side chat is a fork beside its thread (upstream #26901): in no list, told what the
  # thread did since it was forked, and gone with it.
  use ExUnit.Case, async: false

  alias HalC2.Orchestration.SideChat
  alias HalC2.{Shell, StreamState}
  alias HalC2.Test.{Mc, Policy}
  alias HalC2.Test.Mc.World

  @moduletag :tmp_dir
  @thread "Plan billing"

  setup %{tmp_dir: dir} do
    context =
      %{mc: Mc.start(dir), clients: %{}, projects: %{}, threads: %{}}
      |> World.create_project("shop")
      |> then(&World.put_client(&1, World.client(&1)))
      |> World.fake_providers()

    World.put_env("FAKE_CODEX_LOG", Path.join(context.mc.home, "codex-requests.log"))
    World.put_env("FAKE_CODEX_INPUT_LOG", Path.join(context.mc.home, "codex-inputs.jsonl"))
    Shell.subscribe(self())
    %{context: context}
  end

  describe "the first message" do
    setup %{context: context} do
      %{context: finished(context)}
    end

    test "brings what the thread's run in progress has done, read as it is sent", %{
      context: context
    } do
      context = side_chat(context, "Aside")
      # After the side chat opened, before it is asked anything.
      context = busy(context, "approve the clamp")

      World.post_message(context, "Aside", "why clamp?")
      World.await_latest_run(context, "Aside", "completed")

      digest = told(context, "Aside")
      assert digest =~ "User: approve the clamp"
      assert digest =~ "Command: touch x"
      # The finished run is the side chat's own history.
      refute digest =~ "User: hello"
      assert digest =~ "hal_c2_thread_read with threadId #{World.thread_id(context, @thread)}"
      assert List.last(World.provider_prompts(context, "codex")) =~ digest

      # Its messages stay as the user typed them, and only the first one is told.
      assert "why clamp?" in for(m <- World.entities(context, "Aside", "message"), do: m["text"])
      World.post_message(context, "Aside", "and sum?")
      World.await_latest_run(context, "Aside", "completed")
      refute List.last(World.provider_prompts(context, "codex")) =~ "<side_chat>"
      # The thread goes on as if nothing were beside it.
      assert World.latest_run(context, @thread)["status"] in ~w(running waiting)
    end

    test "names nothing done when the thread did nothing since", %{context: context} do
      context = side_chat(context, "Aside")
      World.post_message(context, "Aside", "why clamp?")
      World.await_latest_run(context, "Aside", "completed")
      digest = told(context, "Aside")
      assert digest =~ "You are in a side chat"
      refute digest =~ "Main thread activity"
    end

    test "is told again when the turn that heard it is rewound", %{context: context} do
      context = context |> busy("approve the clamp") |> side_chat("Aside")
      World.post_message(context, "Aside", "why clamp?")
      World.await_latest_run(context, "Aside", "completed")
      digest = told(context, "Aside")

      assert %{reply: {:ok, _}} =
               World.rollback(context, "Aside", 1, %{"restoreFiles" => false})

      World.await_state(context, "Aside", fn state ->
        Enum.any?(StreamState.list(state, "run"), &(&1["status"] == "rolled_back"))
      end)

      World.post_message(context, "Aside", "why sum?")
      World.await_latest_run(context, "Aside", "completed")
      assert List.last(World.provider_prompts(context, "codex")) =~ digest
    end
  end

  describe "the digest" do
    test "is at most 8,000 characters: the request of the run, then the newest", %{
      context: context
    } do
      context = finished(context)
      World.add_run(context, @thread, "running", nil, %{"id" => "r", "userMessageId" => "m-0"})
      message(context, "m-0", "user", "the request")

      for n <- 1..60,
          do: message(context, "m-#{n}", "assistant", "part #{n} " <> String.duplicate("é", 300))

      message(context, "queued", "user", "not sent yet", "none")
      digest = SideChat.digest(side(context))

      assert String.length(digest) <= 8_000
      assert String.length(digest) > 7_000
      assert digest =~ "- User: the request\n- Earlier items truncated.\n"
      assert digest =~ "part 60 "
      refute digest =~ "part 1 "
      refute digest =~ "not sent yet"
    end

    test "cuts one long message, and keeps a call to one line", %{context: context} do
      context = finished(context)
      World.add_run(context, @thread, "running", nil, %{"id" => "r", "userMessageId" => "m-0"})
      message(context, "m-0", "user", String.duplicate("a", 20_000))

      World.put_entity(context, @thread, "turn-item", "call", %{
        "s" => %{
          "id" => "call",
          "runId" => "r",
          "type" => "command_execution",
          "status" => "running",
          "input" => "cat <<E\n" <> String.duplicate("line\n", 500),
          "startedAt" => World.iso_from_now(1)
        }
      })

      digest = SideChat.digest(side(context))
      assert String.length(digest) < 3_500
      assert [_] = Regex.scan(~r/^- User: a+\.\.\.$/m, digest)
      assert [_] = Regex.scan(~r/^- Command: cat <<E line .*\.\.\. \(running\)$/m, digest)
    end
  end

  test "of a thread in its first run starts empty and hears that run", %{context: context} do
    context = World.launch_on(context, @thread, "codex", "approve the clamp")
    await_request(context, @thread)
    assert {:error, _} = fork(context, "Fork", %{})
    context = side_chat(context, "Aside")
    assert World.entities(context, "Aside", "run") == []
    assert World.entities(context, "Aside", "message") == []

    World.post_message(context, "Aside", "why clamp?")
    World.await_latest_run(context, "Aside", "completed")
    assert told(context, "Aside") =~ "User: approve the clamp"
    # The thread's own session is never opened by its side chat.
    assert World.codex_requests(context, "thread/fork") == []
    assert World.codex_requests(context, "thread/resume") == []
  end

  test "copies the thread's modes and model, or takes those the command names", %{
    context: context
  } do
    context =
      World.launch_on(context, @thread, "codex", "hello", %{
        "runtimeMode" => "approval-required",
        "interactionMode" => "plan"
      })

    World.await_runs(context, @thread, ["completed"])
    selection = World.thread(context, @thread)["modelSelection"]
    context = side_chat(context, "Same")

    assert %{
             "runtimeMode" => "approval-required",
             "interactionMode" => "plan",
             "modelSelection" => ^selection
           } = World.thread(context, "Same")

    named = %{
      "runtimeMode" => "full-access",
      "interactionMode" => "default",
      "modelSelection" => %{"instanceId" => "claudeAgent", "model" => "haiku"}
    }

    context = side_chat(context, "Named", named)
    assert Map.take(World.thread(context, "Named"), Map.keys(named)) == named
    assert World.thread(context, "Named")["providerInstanceId"] == "claudeAgent"
    assert World.thread(context, @thread)["runtimeMode"] == "approval-required"
  end

  # Upstream #29752: another model of the same provider is a change only from its own turns.
  test "marks a change of model from its own turns only", %{context: context} do
    context = World.launch_on(context, @thread, "codex", "hello", %{"model" => "gpt-5.5"})
    World.await_runs(context, @thread, ["completed"])
    context = side_chat(context, "Aside", %{"modelSelection" => codex("gpt-5.4")})
    World.post_message(context, "Aside", "why clamp?")
    World.await_latest_run(context, "Aside", "completed")
    assert World.latest_run(context, "Aside")["modelSelection"]["model"] == "gpt-5.4"
    assert changes(context) == []

    World.post_message(context, "Aside", "and sum?", %{"modelSelection" => codex("gpt-5.5")})
    World.await_state(context, "Aside", &(StreamState.list(&1, "run") |> length() == 3))
    World.await_latest_run(context, "Aside", "completed")
    assert [change] = changes(context)
    assert change =~ ~r/5\.4.* → .*5\.5/
  end

  describe "is refused, in words," do
    test "for a side chat, a subagent's thread, a moving one and an empty one", %{
      context: context
    } do
      context = context |> finished() |> side_chat("Aside")
      refused = &elem(fork(context, &1, %{"sideChat" => true}, &2), 1)
      assert refused.("A", "Aside") == "A side chat cannot have a side chat of its own."

      context = World.create_thread(context, "Empty")
      refused = &elem(fork(context, &1, %{"sideChat" => true}, &2), 1)
      assert refused.("B", "Empty") =~ "has no messages yet"

      World.patch_thread(context, @thread, %{"moving" => %{"to" => "elsewhere"}})
      assert refused.("C", @thread) =~ "is moving to another machine"

      World.patch_thread(context, @thread, %{
        "moving" => nil,
        "lineage" => %{"parentThreadId" => "p", "relationshipToParent" => "subagent"}
      })

      assert refused.("D", @thread) =~ "A subagent's thread cannot have a side chat."
    end

    test "in a mode above what the machine's policy allows, unless its thread has it", %{
      context: context
    } do
      context =
        World.launch_on(context, @thread, "codex", "hello", %{"runtimeMode" => "auto"})

      World.await_runs(context, @thread, ["completed"])
      limits = %{"maxRuntimeMode" => "approval-required"}
      Policy.deploy(context.mc.home, Policy.document(%{}, %{"limits" => limits}))
      assert HalC2.ManagedPolicy.load() == :ok

      assert {:error, "Acme limits threads to Supervised."} =
               fork(context, "A", %{"sideChat" => true, "runtimeMode" => "full-access"})

      context =
        context
        |> side_chat("Same")
        |> side_chat("Named", %{"runtimeMode" => "auto"})
        |> side_chat("Lower", %{"runtimeMode" => "approval-required"})

      for {title, mode} <- [Same: "auto", Named: "auto", Lower: "approval-required"],
          do: assert(World.thread(context, "#{title}")["runtimeMode"] == mode)
    end
  end

  test "waits for its thread's worktree to be set up", %{context: context} do
    context = finished(context)
    [run] = World.runs(context, @thread)
    id = World.thread_id(context, @thread)
    state = HalC2.Streams.state(id)
    thread = World.thread(context, @thread)
    assert SideChat.refusal(state, thread) == nil

    waiting = %{
      "id" => "next",
      "ordinal" => run["ordinal"] + 1,
      "status" => "preparing",
      "workspacePreparation" => HalC2.Orchestration.AwaitedWorktree.preparation(%{})
    }

    World.put_entity(context, @thread, "run", "next", %{"s" => waiting})
    refused = SideChat.refusal(HalC2.Streams.state(id), World.thread(context, @thread))
    assert refused =~ "The worktree of #{@thread} is still being set up."
  end

  describe "brought back" do
    setup %{context: context} do
      %{context: context |> finished() |> side_chat("Aside")}
    end

    test "goes with the thread's next message, without what it was told of it", %{
      context: context
    } do
      World.post_message(context, "Aside", "why clamp?")
      World.await_latest_run(context, "Aside", "completed")
      assert {:ok, _} = bring_back(context, "Aside")

      World.post_message(context, @thread, "go on")
      World.await_runs(context, @thread, ["completed", "completed"])
      prompt = List.last(World.provider_prompts(context, "codex"))
      assert prompt =~ "<merged_work>"
      assert prompt =~ "why clamp?"
      refute prompt =~ "<side_chat>"
    end

    test "is refused before it answered, and while the thread runs", %{context: context} do
      assert {:error, message} = bring_back(context, "Aside")
      assert message == "This side chat has no answer to bring back yet."

      World.post_message(context, "Aside", "why clamp?")
      World.await_latest_run(context, "Aside", "completed")
      context = busy(context, "approve the clamp")
      assert {:error, message} = bring_back(context, "Aside")
      assert message =~ "must be idle"
    end
  end

  describe "in no list" do
    setup %{context: context} do
      context = context |> finished() |> side_chat("Aside")
      %{context: context, id: World.thread_id(context, "Aside")}
    end

    test "is not sent to clients, whose thread's row names it", %{context: context, id: id} do
      rows = World.fresh_shell(context)
      refute Map.has_key?(rows, id)

      assert %{"sideChats" => [%{"threadId" => ^id, "title" => "Aside"}]} =
               World.row(context, @thread)
    end

    test "waits for the user on its thread's row, which is not waiting itself", %{
      context: context,
      id: id
    } do
      HalC2.Streams.flush_shell(World.thread_id(context, @thread))
      before = World.row(context, @thread)
      World.post_message(context, "Aside", "approve it")
      request = await_request(context, "Aside")

      row =
        World.await_row(World.thread_id(context, @thread), fn row ->
          match?([%{"pendingRuntimeRequests" => [_ | _]}], row["sideChats"])
        end)

      assert [%{"threadId" => ^id, "pendingRuntimeRequests" => [%{"id" => ^request}]}] =
               row["sideChats"]

      # The rest of the row is as it was: its order, its unread mark, what it waits for.
      assert Map.delete(row, "sideChats") == Map.delete(before, "sideChats")
    end

    test "is found again by its thread after a restart of the shell", %{context: context, id: id} do
      HalC2.Streams.flush_shell(id)
      :ok = stop_supervised(Shell)
      Mc.ensure(Shell)
      assert [%{"threadId" => ^id}] = World.row(context, @thread)["sideChats"]
    end

    test "is not archived with its thread, nor listed among the archived", %{
      context: context,
      id: id
    } do
      assert {:ok, _} = command(context, "thread.archive", @thread)
      World.patch_thread(context, "Aside", %{"archivedAt" => World.iso_from_now(0)})
      HalC2.Streams.flush_shell(id)

      {:ok, %{"threads" => archived}} =
        HalC2.Orchestration.handle("orchestration.getArchivedShellSnapshot", %{})

      assert Enum.map(archived, & &1["id"]) == [World.thread_id(context, @thread)]
    end
  end

  test "is deleted with its thread, and alone leaves it", %{context: context} do
    context = context |> finished() |> side_chat("First") |> side_chat("Second")
    assert {:ok, _} = command(context, "thread.delete", "First")
    HalC2.Streams.flush_shell(World.thread_id(context, "First"))
    World.await_row(World.thread_id(context, @thread), &match?([_], &1["sideChats"]))
    assert World.thread(context, @thread)["deletedAt"] == nil

    World.post_message(context, "Second", "wait here")
    World.await_latest_run(context, "Second", "running")
    assert {:ok, _} = command(context, "thread.delete", @thread)
    World.await_state(context, "Second", &(StreamState.list(&1, "thread") |> hd())["deletedAt"])
    HalC2.Streams.flush_shell(World.thread_id(context, "Second"))
    assert SideChat.of(World.thread_id(context, @thread)) == []
  end

  test "made as its thread is deleted goes with it", %{context: context} do
    context = finished(context)
    test = self()
    hook = {__MODULE__, :delete_source, [test, context]}
    Application.put_env(:hal_c2, :fork_hook, hook)
    on_exit(fn -> Application.delete_env(:hal_c2, :fork_hook) end)
    assert {:error, message} = fork(context, "Aside", %{"sideChat" => true})
    assert message =~ "was deleted"
    assert_received {:made, id}
    [thread] = id |> HalC2.Streams.state() |> StreamState.list("thread")
    assert thread["deletedAt"]
  end

  # Deletes the source of a fork as the side chat has just been written.
  def delete_source(test, context, :beside, source) do
    [{id, _}] = Shell.side_chats(source)
    send(test, {:made, id})
    {:ok, _} = command(context, "thread.delete", @thread)
  end

  def delete_source(_test, _context, _at, _source), do: :ok

  defp codex(model), do: %{"instanceId" => "codex", "model" => model}

  defp changes(context) do
    for %{"selectionChange" => change} <- World.entities(context, "Aside", "turn-item"),
        do: change
  end

  defp finished(context) do
    context = World.launch_on(context, @thread, "codex", "hello")
    World.await_runs(context, @thread, ["completed"])
    context
  end

  # A message whose turn ran a command and waits for the user to approve it.
  defp busy(context, text) do
    World.post_message(context, @thread, text)
    await_request(context, @thread)
    context
  end

  defp await_request(context, title) do
    pending =
      &Enum.find(StreamState.list(&1, "runtime-request"), fn r -> r["status"] == "pending" end)

    pending.(World.await_state(context, title, pending))["id"]
  end

  defp side_chat(context, title, fields \\ %{}) do
    context =
      World.fork_thread(context, @thread, title, Map.put(fields, "sideChat", true))

    :ok = HalC2.Streams.subscribe(World.thread_id(context, title), self(), nil)
    context
  end

  defp fork(context, title, fields, source \\ @thread) do
    %{
      "type" => "thread.fork",
      "commandId" => "cmd-#{System.unique_integer([:positive])}",
      "sourceThreadId" => World.thread_id(context, source),
      "targetThreadId" => "refused-#{title}",
      "sourcePoint" => %{"type" => "latest_stable"}
    }
    |> Map.merge(fields)
    |> HalC2.Orchestration.dispatch()
  end

  defp bring_back(context, title) do
    HalC2.Orchestration.dispatch(%{
      "type" => "thread.merge_back",
      "commandId" => "cmd-#{System.unique_integer([:positive])}",
      "sourceThreadId" => World.thread_id(context, title),
      "targetThreadId" => World.thread_id(context, @thread),
      "sourcePoint" => %{"type" => "latest_stable"}
    })
  end

  defp command(context, type, title) do
    HalC2.Orchestration.dispatch(%{
      "type" => type,
      "commandId" => "cmd-#{System.unique_integer([:positive])}",
      "threadId" => World.thread_id(context, title)
    })
  end

  defp told(context, title) do
    [text] =
      for %{"strategy" => "manual_context", "summaryText" => text} <-
            World.entities(context, title, "context-handoff"),
          do: text

    text
  end

  # A side chat of `@thread` from its last finished run, as `SideChat.digest/1` reads one.
  defp side(context) do
    run = hd(World.runs(context, @thread))
    parent = World.thread_id(context, @thread)

    %{
      "lineage" => %{"sideChat" => true, "parentThreadId" => parent},
      "forkedFrom" => %{"runId" => run["id"]}
    }
  end

  defp message(context, id, role, text, run \\ "r") do
    World.put_entity(context, @thread, "message", id, %{
      "s" => %{
        "id" => id,
        "runId" => run,
        "role" => role,
        "text" => text,
        "createdAt" => World.iso_from_now(1)
      }
    })
  end
end
