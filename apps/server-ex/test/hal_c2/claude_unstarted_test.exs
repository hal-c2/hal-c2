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

  defp last_argv(context) do
    context
    |> World.provider_log("claude")
    |> Enum.flat_map(fn
      %{"argv" => argv} -> [argv]
      _ -> []
    end)
    |> List.last()
  end
end
