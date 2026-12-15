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

    head =
      World.await_value(context, @thread, fn state ->
        state
        |> HalC2.StreamState.list("provider-thread")
        |> Enum.find(&(&1["providerInstanceId"] == "claudeAgent"))
        |> get_in(["nativeConversationHeadRef", "nativeId"])
      end)

    assert is_binary(head)

    World.post_message(context, @thread, "try once")
    World.await_latest_run(context, @thread, "failed")

    thread = claude_thread(context)
    assert get_in(thread, ["nativeConversationHeadRef", "nativeId"]) == head
    assert thread["unconfirmedRunId"] == nil
  end

  defp claude_thread(context) do
    context
    |> World.thread_id(@thread)
    |> HalC2.Streams.state()
    |> HalC2.StreamState.list("provider-thread")
    |> Enum.find(&(&1["providerInstanceId"] == "claudeAgent"))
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

  defp resume_of(context) do
    argv =
      context
      |> World.provider_log("claude")
      |> Enum.flat_map(fn
        %{"argv" => argv} -> [argv]
        _ -> []
      end)
      |> List.last()

    argv |> Enum.drop_while(&(&1 != "--resume")) |> Enum.at(1)
  end
end
