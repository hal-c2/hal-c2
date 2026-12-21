defmodule HalC2.ClaudeClearRollbackTest do
  # A native `/clear` turn goes on in a new Claude session. When it started at a message
  # a rewind went back to, that message is in the cleared session: recorded as where a
  # rewind to the `/clear` turn resumes, it would ask Claude to resume the new session
  # at a message only the old one has (#3320).
  use ExUnit.Case, async: false

  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  @moduletag :tmp_dir
  @thread "Build"

  test "a /clear turn after a rewind keeps no message of the cleared session", %{tmp_dir: dir} do
    context =
      %{mc: Mc.start(dir), clients: %{}, projects: %{}, threads: %{}}
      |> World.create_project("shop")
      |> then(&World.put_client(&1, World.client(&1)))
      |> World.fake_providers()
      |> World.launch_on(@thread, "claudeAgent", "first question")

    World.await_latest_run(context, @thread, "completed")
    World.post_message(context, @thread, "second question")
    World.await_latest_run(context, @thread, "completed")
    context = World.rollback(context, @thread, 1, %{"restoreFiles" => false})
    assert {:ok, _} = context.reply
    cleared = claude_session(context)

    World.post_message(context, @thread, "/clear")
    clear = World.await_latest_run(context, @thread, "completed")
    assert clear["ordinal"] == 3
    assert claude_session(context) not in [nil, cleared]

    turn = provider_turn(context, clear["ordinal"])
    assert get_in(turn, ["nativeTurnRef", "nativeId"]) == nil

    # Once Claude has answered in the new session, a rewind to the `/clear` turn has
    # nothing of it to go back to: it is refused, and the thread resumes the new
    # session whole.
    World.post_message(context, @thread, "after the clear")

    World.await_value(context, @thread, fn state ->
      state
      |> HalC2.StreamState.list("run")
      |> Enum.any?(&(&1["ordinal"] == clear["ordinal"] + 1 and &1["status"] == "completed"))
    end)

    context = World.rollback(context, @thread, clear["ordinal"], %{"restoreFiles" => false})
    assert {:error, message} = context.reply
    assert message =~ "no message was recorded for that turn"
    assert get_in(claude_thread(context), ["nativeConversationHeadRef", "nativeId"]) == nil
  end

  # A rewind to a turn from before the `/clear` resumes the session that turn's message is
  # in, not the thread's new one, which holds no such message (#3396).
  test "a rewind to a turn before a /clear resumes the cleared session", %{tmp_dir: dir} do
    context =
      %{mc: Mc.start(dir), clients: %{}, projects: %{}, threads: %{}}
      |> World.create_project("shop")
      |> then(&World.put_client(&1, World.client(&1)))
      |> World.fake_providers()
      |> World.launch_on(@thread, "claudeAgent", "first question")

    World.await_latest_run(context, @thread, "completed")
    cleared = claude_session(context)
    head = get_in(provider_turn(context, 1), ["nativeTurnRef", "nativeId"])
    assert is_binary(cleared) and is_binary(head)

    World.post_message(context, @thread, "/clear")
    World.await_latest_run(context, @thread, "completed")
    World.post_message(context, @thread, "after the clear")

    World.await_value(context, @thread, fn state ->
      state
      |> HalC2.StreamState.list("run")
      |> Enum.any?(&(&1["ordinal"] == 3 and &1["status"] == "completed"))
    end)

    assert claude_session(context) not in [nil, cleared]

    context = World.rollback(context, @thread, 1, %{"restoreFiles" => false})
    assert {:ok, _} = context.reply
    assert claude_session(context) == cleared
    assert get_in(claude_thread(context), ["nativeConversationHeadRef", "nativeId"]) == head
  end

  defp provider_turn(context, ordinal) do
    context
    |> World.thread_id(@thread)
    |> HalC2.Streams.state()
    |> HalC2.StreamState.list("provider-turn")
    |> Enum.find(&(&1["ordinal"] == ordinal))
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
end
