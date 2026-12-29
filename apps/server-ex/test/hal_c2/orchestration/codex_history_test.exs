defmodule HalC2.Orchestration.CodexHistoryTest do
  # How Codex gets a conversation the thread had with another agent: as history of its own
  # native thread, right before the first message there, or in front of that message on a
  # Codex that cannot take it. Either way once, whatever fails between the two.
  use ExUnit.Case, async: false

  alias HalC2.{Orchestration, StreamState}
  alias HalC2.Orchestration.Effects

  @moduletag :tmp_dir
  @moduletag capture_log: true
  @fake_codex Path.expand("../../support/fake_codex.py", __DIR__)
  @fake_claude Path.expand("../../support/fake_claude.py", __DIR__)
  @codex %{"instanceId" => "codex", "model" => "gpt-5.4"}
  @claude %{"instanceId" => "claudeAgent", "model" => "claude-haiku-4-5"}

  setup %{tmp_dir: dir} do
    work = Path.join(dir, "work")
    for folder <- [work, Path.join(dir, "codex")], do: File.mkdir_p!(folder)
    {_, 0} = System.cmd("git", ~w(init -q -b main), cd: work)

    Application.put_env(:hal_c2, :home, dir)
    Application.put_env(:hal_c2, :claude_command, ["python3", "-u", @fake_claude])

    on_exit(fn ->
      for key <- [:codex_command, :claude_command, :json_rpc_call_ms],
          do: Application.delete_env(:hal_c2, key)
    end)

    start_supervised!({HalC2.Store, path: Path.join(dir, "hal-c2.sqlite")})
    start_supervised!(HalC2.Streams)
    start_supervised!(HalC2.Shell)
    start_supervised!(Effects)

    for registry <- [HalC2.Codex.Registry, HalC2.Claude.Registry, HalC2.Acp.Registry],
        do: start_supervised!({Registry, keys: :unique, name: registry}, id: registry)

    start_supervised!({DynamicSupervisor, name: HalC2.Codex.Supervisor, strategy: :one_for_one})
    %{work: work, log: Path.join(dir, "codex.log"), dir: dir}
  end

  describe "a thread handed to Codex" do
    test "is its native thread's own history, and the message is what the user wrote", context do
      id = handed(context, [])
      assert run(id, "and now?") == "completed"

      assert [%{"threadId" => thread, "items" => [item]}] = asked(context, "thread/inject_items")
      assert %{"type" => "message", "role" => "user", "content" => [%{"text" => given}]} = item
      # What Codex reads as something outside the user's own words.
      assert given =~ ~r/\A<external_conversation>.*<\/external_conversation>\z/s
      assert given =~ "User: repeat one\n"
      assert [%{"threadId" => ^thread} = turn] = asked(context, "turn/start")
      assert texts(turn) == ["and now?"]

      # Once: the next message goes on in that conversation.
      assert run(id, "and then?") == "completed"
      assert [_only] = asked(context, "thread/inject_items")
      assert held(context, id) == [:history, "and now?", "and then?"]
    end

    test "has it in front of the message on a Codex that has no such method", context do
      id = handed(context, ["FAKE_CODEX_NO_INJECT=1"])
      assert run(id, "and now?") == "completed"
      assert errors(id) == []

      assert [turn] = asked(context, "turn/start")
      assert [text] = texts(turn)
      assert text =~ "User: repeat one\n"
      assert text =~ ~r/<\/conversation_history>\n\nand now\?\z/

      assert run(id, "and then?") == "completed"
      assert held(context, id) == [{:history, "and now?"}, "and then?"]
    end

    test "says so when Codex refuses the history, and has it once with the next message",
         %{dir: dir} = context do
      refuse = Path.join(dir, "refuse-history")
      File.write!(refuse, "")
      id = handed(context, ["FAKE_CODEX_REJECT_INJECT_FILE=" <> refuse])

      assert run(id, "and now?") == "failed"
      assert [error] = errors(id)
      assert error =~ "did not take the thread's earlier conversation: thread not loaded"
      assert asked(context, "turn/start") == []

      assert run(id, "and then?") == "completed"
      assert held(context, id) == [:history, "and then?"]
    end

    test "has it once with the next message when Codex never answers", %{dir: dir} = context do
      silent = Path.join(dir, "silent")
      File.write!(silent, "")
      id = handed(context, ["FAKE_CODEX_SILENT_INJECT_FILE=" <> silent])
      Application.put_env(:hal_c2, :json_rpc_call_ms, 1_000)

      assert run(id, "and now?") == "failed"
      assert [error] = errors(id)
      assert error =~ "did not take the thread's earlier conversation: Codex did not answer"

      Application.delete_env(:hal_c2, :json_rpc_call_ms)
      File.rm!(silent)
      assert run(id, "and then?") == "completed"
      assert held(context, id) == [:history, "and then?"]
    end

    test "has it once when Codex took the history and refused the message",
         %{dir: dir} = context do
      refuse = Path.join(dir, "refuse-turn")
      File.write!(refuse, "not now")
      id = handed(context, ["FAKE_CODEX_REFUSE_START=" <> refuse])
      assert run(id, "and now?") == "failed"
      assert [_] = asked(context, "thread/inject_items")

      File.rm!(refuse)
      assert run(id, "and then?") == "completed"
      assert held(context, id) == [:history, "and then?"]
    end

    test "has it once when Codex took the history and died", context do
      id = handed(context, [])
      assert run(id, "exit before starting") == "failed"
      assert [_] = asked(context, "thread/inject_items")

      assert run(id, "and then?") == "completed"
      assert held(context, id) == [:history, "and then?"]
    end

    test "has it once when the MC stopped between the history and the message",
         %{dir: dir} = context do
      hold = Path.join(dir, "hold-history")
      {_, 0} = System.cmd("mkfifo", [hold])
      id = handed(context, ["FAKE_CODEX_SILENT_INJECT_FILE=" <> hold])
      sent = Task.async(fn -> dispatch(id, "and now?") end)
      assert {"held\n", 0} = System.cmd("head", ["-n1", hold])

      # The runtime goes with the MC, and what starts next ends the run it left.
      stop_supervised!(HalC2.Codex.Supervisor)
      first = Task.await(sent, HalC2.Test.Wait.ms())
      File.rm!(hold)
      start_supervised!({DynamicSupervisor, name: HalC2.Codex.Supervisor, strategy: :one_for_one})
      HalC2.Orchestration.Recovery.run()
      await_status(id, first, ~w(failed interrupted cancelled))

      assert run(id, "and then?") == "completed"
      assert held(context, id) == [:history, "and then?"]
    end

    test "has it with the first message after a command that sends Codex none", context do
      id = handed(context, [])
      assert run(id, "/goal") == "completed"
      assert asked(context, "thread/inject_items") == []

      assert run(id, "and then?") == "completed"
      assert held(context, id) == [:history, "and then?"]
    end
  end

  test "a goal's first turn has it as history, and the goal alone as the message", context do
    id = handed(context, [])
    assert run(id, "/goal fix the tests") == "completed"
    assert [:history, prompt] = held(context, id)
    assert prompt =~ "fix the tests"
    refute prompt =~ "repeat one"
  end

  test "a native thread Codex lost is left for one given the whole thread", context do
    id = thread(context, @codex, [])
    assert run(id, "one") == "completed"
    stop_supervised!(HalC2.Codex.Supervisor)
    start_supervised!({DynamicSupervisor, name: HalC2.Codex.Supervisor, strategy: :one_for_one})
    for rollout <- rollouts(context, "*"), do: File.rm!(rollout)

    assert run(id, "two") == "completed"

    assert [%{"items" => [%{"content" => [%{"text" => given}]}]}] =
             asked(context, "thread/inject_items")

    assert given =~ "User: one\n"
    refute given =~ "two"
    assert held(context, id) == [:history, "two"]
  end

  test "one Codex lost before a command that sends it nothing is still owed the whole thread",
       context do
    id = thread(context, @codex, [])
    assert run(id, "one") == "completed"
    stop_supervised!(HalC2.Codex.Supervisor)
    start_supervised!({DynamicSupervisor, name: HalC2.Codex.Supervisor, strategy: :one_for_one})
    for rollout <- rollouts(context, "*"), do: File.rm!(rollout)

    assert run(id, "/goal") == "completed"
    # Codex's runtime goes as another agent takes over.
    assert run(id, "repeat elsewhere", @claude) == "completed"
    assert run(id, "two", @codex) == "completed"

    assert [%{"items" => [%{"content" => [%{"text" => given}]}]}] =
             asked(context, "thread/inject_items")

    assert given =~ "User: one\n"
    assert given =~ "User: repeat elsewhere\n"
    assert held(context, id) == [:history, "two"]
  end

  describe "a fork" do
    test "of another agent's thread has the source's conversation as history", context do
      source = thread(context, @claude, [])
      assert run(source, "repeat one") == "completed"
      id = fork(source)
      assert run(id, "and now?", @codex) == "completed"
      assert held(context, id) == [:history, "and now?"]
    end

    test "Codex makes itself is given nothing, and its merge-back is told in front", context do
      source = thread(context, @codex, [])
      assert run(source, "one") == "completed"
      id = fork(source)
      assert run(id, "two") == "completed"
      assert context |> asked("turn/start") |> List.last() |> texts() == ["two"]

      {:ok, _} =
        Orchestration.dispatch(%{
          "type" => "thread.merge_back",
          "commandId" => "merge-back",
          "sourceThreadId" => id,
          "targetThreadId" => source
        })

      assert run(source, "three") == "completed"
      assert [text] = context |> asked("turn/start") |> List.last() |> texts()
      assert text =~ "<merged_work>"
      assert text =~ ~r/\n\nthree\z/
      assert asked(context, "thread/inject_items") == []
    end
  end

  test "what a conversation already going missed comes in front of the message", context do
    id = thread(context, @codex, [])
    assert run(id, "one") == "completed"
    assert run(id, "repeat elsewhere", @claude) == "completed"
    assert run(id, "two", @codex) == "completed"

    assert asked(context, "thread/inject_items") == []
    assert ["one", {:history, "two"}] = held(context, id)
    assert context |> asked("turn/start") |> List.last() |> texts() |> hd() =~ "repeat elsewhere"
  end

  describe "a rewind" do
    test "to the start leaves nothing of it", context do
      id = handed(context, [])
      assert run(id, "and now?") == "completed"
      assert {:ok, _} = rewind(id, 0)
      assert run(id, "again") == "completed"
      assert [_only] = asked(context, "thread/inject_items")
      assert held(context, id) == ["again"]
    end

    test "to a later message keeps the history and the native thread", context do
      id = handed(context, [])
      for text <- ["and now?", "and then?", "and last?"], do: assert(run(id, text) == "completed")

      assert {:ok, _} = rewind(id, 3)
      assert {:ok, _} = rewind(id, 2)
      assert run(id, "again") == "completed"

      assert [_only] = asked(context, "thread/start")
      assert [_only] = asked(context, "thread/inject_items")
      assert held(context, id) == [:history, "and now?", "again"]
    end

    test "to the start, made again, still leaves nothing of it", context do
      id = handed(context, [])

      for text <- ["and now?", "again"] do
        assert run(id, text) == "completed"
        assert {:ok, _} = rewind(id, 0)
      end

      assert run(id, "once more") == "completed"
      assert held(context, id) == ["once more"]
    end
  end

  # A thread whose first run, "repeat one", was Claude's, and whose next is on Codex.
  defp handed(context, env) do
    id = thread(context, @claude, env)
    assert run(id, "repeat one") == "completed"

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "provider.switch",
        "threadId" => id,
        "modelSelection" => @codex
      })

    id
  end

  # A thread forked from the last run of `source`.
  defp fork(source) do
    id = "thread-#{System.unique_integer([:positive])}"
    :ok = HalC2.Streams.subscribe(id, self(), nil)

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.fork",
        "commandId" => "fork-#{id}",
        "createdBy" => "user",
        "creationSource" => "web",
        "sourceThreadId" => source,
        "targetThreadId" => id,
        "sourcePoint" => %{"type" => "run", "runId" => List.last(rows(source, "run"))["id"]}
      })

    id
  end

  # An idle thread, and a fake Codex started with `env` whose threads are what it was
  # given and told.
  defp thread(%{work: work, dir: dir, log: log}, selection, env) do
    env =
      [
        "FAKE_CODEX_LOG=" <> log,
        "CODEX_HOME=" <> Path.join(dir, "codex"),
        "FAKE_SESSIONS=1",
        "FAKE_CODEX_IN_PLACE=1",
        "FAKE_CODEX_PROCESS_TURN_IDS=1"
      ] ++ env

    Application.put_env(:hal_c2, :codex_command, ["env" | env] ++ ["python3", "-u", @fake_codex])
    id = "thread-#{System.unique_integer([:positive])}"
    :ok = HalC2.Streams.subscribe(id, self(), nil)

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.create",
        "threadId" => id,
        "projectId" => "project-1",
        "title" => "History",
        "modelSelection" => selection,
        "runtimeMode" => "full-access",
        "interactionMode" => "default",
        "worktreePath" => work
      })

    id
  end

  # Sends `text`, on `selection` when given, and waits for its run to end, its checkpoint
  # taken; how it ended.
  defp run(id, text, selection \\ nil) do
    run = dispatch(id, text, selection)
    status = await_status(id, run, ["completed", "failed"])
    :ok = Effects.drain(id)
    status
  end

  defp dispatch(id, text, selection \\ nil) do
    message = "message-#{System.unique_integer([:positive])}"

    {:ok, _} =
      Orchestration.dispatch(
        Map.merge(
          %{
            "type" => "message.dispatch",
            "threadId" => id,
            "messageId" => message,
            "text" => text,
            "attachments" => [],
            "dispatchMode" => %{"type" => "queue_after_active"}
          },
          if(selection, do: %{"modelSelection" => selection}, else: %{})
        )
      )

    Enum.find(rows(id, "run"), &(&1["userMessageId"] == message))["id"]
  end

  defp rewind(id, ordinal) do
    scope = HalC2.Checkpoint.scope_id(id)

    Orchestration.dispatch(%{
      "type" => "checkpoint.rollback",
      "threadId" => id,
      "scopeId" => scope,
      "checkpointId" => HalC2.Checkpoint.checkpoint_id(scope, ordinal),
      "restoreFiles" => false
    })
  end

  # What the native thread the next message goes to holds of the user's side: the texts,
  # `:history` for a conversation it was given, `{:history, text}` for one in front of a
  # text.
  defp held(context, id) do
    thread = Enum.find(rows(id, "provider-thread"), &(&1["driver"] == "codex"))
    [rollout] = rollouts(context, thread["nativeThreadRef"]["nativeId"])

    for line <- File.stream!(rollout),
        %{"payload" => %{"role" => "user", "content" => [%{"text" => text}]}} <-
          [JSON.decode!(line)] do
      case String.split(text, "</conversation_history>") do
        [text] -> text
        [_, "</external_conversation>"] -> :history
        [_, "\n\n" <> text] -> {:history, text}
      end
    end
  end

  defp rollouts(%{dir: dir}, native),
    do: Path.wildcard(Path.join([dir, "codex", "sessions/*/*/*", "rollout-*-#{native}.jsonl"]))

  defp errors(id),
    do: for(%{"type" => "error"} = item <- rows(id, "turn-item"), do: item["failure"]["message"])

  defp texts(%{"input" => input}), do: for(%{"type" => "text", "text" => text} <- input, do: text)

  defp rows(id, kind),
    do: id |> HalC2.Streams.ensure() |> HalC2.Streams.Server.state() |> StreamState.list(kind)

  defp await_status(id, run, wanted) do
    status = Enum.find(rows(id, "run"), &(&1["id"] == run))["status"]

    if status in wanted do
      status
    else
      receive do
        {:hal_c2_stream, ^id, _} -> await_status(id, run, wanted)
      after
        15_000 -> flunk("the run is #{status}, not #{inspect(wanted)}")
      end
    end
  end

  # What Codex was asked with `method`, in order.
  defp asked(%{log: log}, method) do
    for line <- File.stream!(log),
        %{"method" => ^method, "params" => params} <- [JSON.decode!(line)],
        do: params
  end
end
