defmodule HalC2.ClaudeUnstartedTest do
  # A turn whose CLI exits before taking its prompt never reached Claude: the run
  # fails, and the provider thread is left as the run found it, so the next turn
  # resumes the conversation (Upstream #25660).
  use ExUnit.Case, async: false

  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  @moduletag :tmp_dir
  @thread "Build"

  setup %{tmp_dir: dir} do
    context =
      %{mc: Mc.start(dir), clients: %{}, projects: %{}, threads: %{}}
      |> World.create_project("shop")
      |> then(&World.put_client(&1, World.client(&1)))
      |> World.fake_providers()
      |> World.launch_on(@thread, "claudeAgent", "first question")

    World.await_runs(context, @thread, ["completed"])
    command = Application.get_env(:hal_c2, :claude_command)
    Application.put_env(:hal_c2, :claude_command, [Path.join(dir, "no-claude")])
    on_exit(fn -> Application.put_env(:hal_c2, :claude_command, command) end)
    {:ok, context: context, command: command}
  end

  test "a turn Claude cannot be started for keeps the session", %{
    context: context,
    command: command
  } do
    session = claude_session(context)
    assert is_binary(session)
    release_claude(context)

    World.post_message(context, @thread, "try once")
    World.await_latest_run(context, @thread, "failed")

    thread = claude_thread(context)
    assert get_in(thread, ["nativeThreadRef", "nativeId"]) == session
    assert thread["unconfirmedRunId"] == nil
    assert thread["lastRunOrdinal"] == 1

    Application.put_env(:hal_c2, :claude_command, command)
    World.post_message(context, @thread, "where are we")
    World.await_latest_run(context, @thread, "completed")

    assert resume_of(context) == session
    assert claude_session(context) == session
  end

  test "a turn Claude cannot be started for keeps the rollback head", %{context: context} do
    World.post_message(context, @thread, "second question")
    World.await_latest_run(context, @thread, "completed")
    context = World.rollback(context, @thread, 1, %{"restoreFiles" => false})
    assert {:ok, _} = context.reply

    head = await_head(context)
    assert is_binary(head)

    World.post_message(context, @thread, "try once")
    World.await_latest_run(context, @thread, "failed")

    thread = claude_thread(context)
    assert get_in(thread, ["nativeConversationHeadRef", "nativeId"]) == head
    assert thread["unconfirmedRunId"] == nil
  end

  # A session Claude cannot resume starts a new conversation, which resumes at nothing
  # (`new_conversation/1`); its process ending before it takes the prompt still puts
  # the head the turn set aside back.
  test "a new conversation that exits before taking the prompt keeps the rollback head",
       %{context: context, command: command, tmp_dir: dir} do
    World.post_message(context, @thread, "second question")
    World.await_latest_run(context, @thread, "completed")
    context = World.rollback(context, @thread, 1, %{"restoreFiles" => false})
    assert {:ok, _} = context.reply
    head = await_head(context)
    assert is_binary(head)
    session = claude_session(context)
    release_claude(context)

    # Every resume ends before `initialize`, Claude finding no such conversation; a new
    # session ends on its first message.
    claude = Path.join(dir, "claude-no-resume")

    File.write!(claude, """
    #!/bin/sh
    for arg in "$@"; do
      [ "$arg" = --resume ] && { echo "No conversation found with session ID: x" >&2; exit 1; }
    done
    FAKE_CLAUDE_EXIT_ON_PROMPT=1 exec #{Enum.map_join(command, " ", &"'#{&1}'")} "$@"
    """)

    File.chmod!(claude, 0o755)
    Application.put_env(:hal_c2, :claude_command, [claude])

    World.post_message(context, @thread, "try once")
    World.await_latest_run(context, @thread, "failed")

    thread = claude_thread(context)
    assert get_in(thread, ["nativeConversationHeadRef", "nativeId"]) == head
    assert get_in(thread, ["nativeThreadRef", "nativeId"]) == session
    assert thread["unconfirmedRunId"] == nil

    Application.put_env(:hal_c2, :claude_command, command)
    World.post_message(context, @thread, "where are we")
    World.await_latest_run(context, @thread, "completed")

    assert resume_of(context) == session
    assert resume_at_of(context) == head
  end

  # A resume Claude ends before `initialize` for another reason than the session being
  # gone never reached the conversation: the turn fails, and the next one resumes the
  # same session at the same message rather than a new one handed the thread
  # (Upstream #34762).
  test "a resume Claude rejects before the prompt keeps the session and its head", %{
    context: context,
    command: command
  } do
    Application.put_env(:hal_c2, :claude_command, command)
    World.post_message(context, @thread, "second question")
    World.await_latest_run(context, @thread, "completed")
    context = World.rollback(context, @thread, 1, %{"restoreFiles" => false})
    assert {:ok, _} = context.reply
    head = await_head(context)
    session = claude_session(context)
    release_claude(context)

    World.put_os_env("FAKE_CLAUDE_RESUME_FAILS", "API Error: 529 Overloaded")
    World.post_message(context, @thread, "try once")
    World.await_latest_run(context, @thread, "failed")
    World.put_os_env("FAKE_CLAUDE_RESUME_FAILS", nil)

    [failed] = Enum.filter(World.runs(context, @thread), &(&1["status"] == "failed"))
    assert failed["failure"] =~ "API Error: 529 Overloaded"
    assert resume_of(context) == session
    thread = claude_thread(context)
    assert get_in(thread, ["nativeThreadRef", "nativeId"]) == session
    assert get_in(thread, ["nativeConversationHeadRef", "nativeId"]) == head
    assert thread["unconfirmedRunId"] == nil

    World.post_message(context, @thread, "where are we")
    World.await_latest_run(context, @thread, "completed")

    assert resume_of(context) == session
    assert resume_at_of(context) == head
    assert claude_session(context) == session
  end

  # A Claude that refuses full access as root says so among whatever else it printed, and
  # starts again once it can (upstream #23804).
  test "a turn refused full access as root says only that, and the next one starts",
       %{context: context, command: command} do
    session = claude_session(context)
    release_claude(context)
    Application.put_env(:hal_c2, :claude_command, command)
    # The fake launched below reads it; the thread was made in full access.
    World.put_os_env("FAKE_CLAUDE_AS_ROOT", "Warning: a deprecated API is used")
    World.post_message(context, @thread, "try once")
    World.await_latest_run(context, @thread, "failed")

    assert List.last(World.runs(context, @thread))["failure"] ==
             "Full access cannot be used with root or sudo privileges. Claude said: " <>
               "--dangerously-skip-permissions cannot be used with root/sudo privileges " <>
               "for security reasons"

    World.put_os_env("FAKE_CLAUDE_AS_ROOT", nil)
    World.post_message(context, @thread, "where are we")
    World.await_latest_run(context, @thread, "completed")
    assert resume_of(context) == session
  end

  # #3519's second counterexample: the turn that could not start reached no Claude, so
  # the next turn, which resumes the session, hands Claude its message before its own,
  # as it does a turn refused for background work (Upstream #16287). The user wrote it
  # in the thread, and Claude answering as if it was never said would be answering
  # another conversation.
  test "a message whose turn Claude could not be started for reaches Claude with the next",
       %{context: context, command: command} do
    session = claude_session(context)
    release_claude(context)

    World.post_message(context, @thread, "enter plan mode yourself")
    World.await_latest_run(context, @thread, "failed")

    Application.put_env(:hal_c2, :claude_command, command)
    World.post_message(context, @thread, "where are we")
    World.await_latest_run(context, @thread, "completed")

    assert resume_of(context) == session
    sent = List.last(said(context))
    assert [history, "where are we"] = String.split(sent, "</conversation_history>\n\n")
    assert history =~ "User: enter plan mode yourself"
    refute history =~ "first question"
  end

  # hal-c2#4060: stopped, the run is not a failed one, and its message went nowhere as well.
  test "a message whose turn was stopped as Claude ended before taking it reaches Claude with the next",
       %{context: context, command: command, tmp_dir: dir} do
    session = claude_session(context)
    release_claude(context)

    # Claude reads the message and ends only once the stop is on its way.
    gate = Path.join(dir, "claude-ends")
    World.put_os_env("FAKE_CLAUDE_EXIT_ON_PROMPT", gate)
    Application.put_env(:hal_c2, :claude_command, command)
    World.post_message(context, @thread, "never read")
    World.await_latest_run(context, @thread, "running")
    HalC2.Test.CallTrace.calls({HalC2.Claude.Session, :control, 2}, [[:_, "interrupt"]])

    stop =
      Task.async(fn ->
        HalC2.Orchestration.dispatch(%{
          "type" => "run.interrupt",
          "threadId" => World.thread_id(context, @thread),
          "stopDelegated" => true
        })
      end)

    assert_receive {:trace, _, :call, {_, :control, _}}, 10_000
    File.write!(gate, "")
    assert {:ok, _} = Task.await(stop, 20_000)
    World.await_latest_run(context, @thread, "interrupted")
    assert [_, %{"unsent" => true}] = World.runs(context, @thread)

    World.put_os_env("FAKE_CLAUDE_EXIT_ON_PROMPT", nil)
    World.post_message(context, @thread, "where are we")
    World.await_latest_run(context, @thread, "completed")

    assert resume_of(context) == session
    sent = List.last(said(context))
    assert [history, "where are we"] = String.split(sent, "</conversation_history>\n\n")
    assert history =~ "User: never read"
    assert history =~ "the user stopped this run"
    refute history =~ "first question"

    World.post_message(context, @thread, "and now")
    World.await_latest_run(context, @thread, "completed")
    assert List.last(said(context)) == "and now"
  end

  # #3519's first counterexample: a first turn that could not start leaves its message
  # in the thread, so the first session Claude starts is handed it. Claude finishing
  # that handoff's prompt without starting a turn leaves the handoff unconfirmed: the
  # next turn starts a new session handed the whole thread again, rather than resume
  # a conversation that may lack it.
  test "a handoff Claude never started after a turn that could not start goes again",
       %{context: context, command: command} do
    context = World.launch_on(context, "Fresh", "claudeAgent", "survey in the background")
    World.await_latest_run(context, "Fresh", "failed")

    Application.put_env(:hal_c2, :claude_command, command)
    before = length(said(context))
    World.post_message(context, "Fresh", "never start a turn")
    World.await_latest_run(context, "Fresh", "failed")

    assert [handed] = Enum.drop(said(context), before)
    assert handed =~ "User: survey in the background"
    assert resume_of(context) == nil

    launched = length(argvs(context))
    World.post_message(context, "Fresh", "hello")
    World.await_latest_run(context, "Fresh", "completed")

    assert length(argvs(context)) == launched + 1
    assert resume_of(context) == nil

    assert [history, "hello"] =
             String.split(List.last(said(context)), "</conversation_history>\n\n")

    assert history =~ "User: survey in the background"
    assert history =~ "User: never start a turn"
  end

  # #3519's third counterexample: the history handed on is not the user's message. A
  # resumed Claude that first reports background work its last process left running
  # still starts the prompt it queued when the history quotes a message Claude never
  # started a turn for.
  test "a handed-on message Claude never started does not stop the next turn",
       %{context: context, command: command} do
    release_claude(context)
    World.post_message(context, @thread, "never start a turn, mid-answer")
    World.await_latest_run(context, @thread, "failed")

    Application.put_env(:hal_c2, :claude_command, command)
    World.put_os_env("FAKE_CLAUDE_ORPHANED", "task-agent-1")
    World.post_message(context, @thread, "where are we")
    World.await_latest_run(context, @thread, "completed")

    assert [history, "where are we"] =
             String.split(List.last(said(context)), "</conversation_history>\n\n")

    assert history =~ "User: never start a turn, mid-answer"
  end

  # A settle that ends background work a dead process left leaves the next turn a note
  # naming it. Claude takes neither the turn that cannot start nor the prompt it never
  # starts a turn for, so the note goes with each prompt until Claude starts one.
  test "the note about ended background work goes again until Claude starts a turn",
       %{context: context, command: command, tmp_dir: dir} do
    Application.put_env(:hal_c2, :claude_command, command)
    World.post_message(context, @thread, "survey in the background")
    World.await_latest_run(context, @thread, "completed")
    kill_claude(context)
    assert :ok = HalC2.Orchestration.release_session(World.thread_id(context, @thread))
    assert note(context) =~ "npm run build"

    Application.put_env(:hal_c2, :claude_command, [Path.join(dir, "no-claude")])
    World.post_message(context, @thread, "try once")
    World.await_latest_run(context, @thread, "failed")
    assert note(context) =~ "npm run build"

    Application.put_env(:hal_c2, :claude_command, command)
    before = length(said(context))
    World.post_message(context, @thread, "never start a turn")
    World.await_runs(context, @thread, ~w(completed completed failed failed))
    World.post_message(context, @thread, "where are we")
    World.await_latest_run(context, @thread, "completed")
    World.post_message(context, @thread, "and now")
    World.await_runs(context, @thread, ~w(completed completed failed failed completed completed))

    assert [never_started, taken, "and now"] = Enum.drop(said(context), before)

    for sent <- [never_started, taken] do
      assert "<server_restart>\nThe process you ran in stopped" <> _ = sent
      assert sent =~ "the command `npm run build`"
      assert length(String.split(sent, "<server_restart>")) == 2
    end

    assert note(context) == nil
  end

  defp note(context) do
    id = World.thread_id(context, @thread)
    (id |> HalC2.Streams.state() |> HalC2.StreamState.get("thread"))[id]["restartNote"]
  end

  # The thread's Claude runtime dies without its terminate/2, as one out of memory does,
  # once the sidebar row, which a release reads, lists the work it left.
  defp kill_claude(context) do
    HalC2.Streams.flush_shell(World.thread_id(context, @thread))
    [{runtime, _}] = Registry.lookup(HalC2.Claude.Registry, World.thread_id(context, @thread))
    ref = Process.monitor(runtime)
    Process.exit(runtime, :kill)
    assert_receive {:DOWN, ^ref, :process, _, _}, 5_000
  end

  # The user messages Claude's processes read, oldest first.
  defp said(context) do
    for %{"in" => %{"type" => "user", "message" => %{"content" => content}}} <-
          World.provider_log(context, "claude"),
        do: text_of(content)
  end

  defp text_of(content) when is_binary(content), do: content

  defp text_of(blocks),
    do: Enum.map_join(blocks, &if(&1["type"] == "text", do: &1["text"], else: ""))

  defp claude_thread(context) do
    context
    |> World.thread_id(@thread)
    |> HalC2.Streams.state()
    |> HalC2.StreamState.list("provider-thread")
    |> Enum.find(&(&1["providerInstanceId"] == "claudeAgent"))
  end

  defp await_head(context) do
    World.await_value(context, @thread, fn state ->
      state
      |> HalC2.StreamState.list("provider-thread")
      |> Enum.find(&(&1["providerInstanceId"] == "claudeAgent"))
      |> get_in(["nativeConversationHeadRef", "nativeId"])
    end)
  end

  defp claude_session(context),
    do: get_in(claude_thread(context), ["nativeThreadRef", "nativeId"])

  # Lets go of the thread's Claude process, as the idle sweep does.
  defp release_claude(context) do
    case Registry.lookup(HalC2.Claude.Registry, World.thread_id(context, @thread)) do
      [{runtime, _}] ->
        ref = Process.monitor(runtime)
        assert :ok = GenServer.call(runtime, :release)
        assert_receive {:DOWN, ^ref, :process, _, _}, 5_000

      [] ->
        :ok
    end
  end

  defp resume_of(context),
    do: last_argv(context) |> Enum.drop_while(&(&1 != "--resume")) |> Enum.at(1)

  defp resume_at_of(context) do
    Enum.find_value(last_argv(context), fn
      "--resume-session-at=" <> head -> head
      _ -> nil
    end)
  end

  defp last_argv(context), do: context |> argvs() |> List.last()

  # What each Claude process the MC started was started with, oldest first.
  defp argvs(context) do
    context
    |> World.provider_log("claude")
    |> Enum.flat_map(fn
      %{"argv" => argv} -> [argv]
      _ -> []
    end)
  end
end
