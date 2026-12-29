defmodule HalC2.ClaudeMovedProjectTest do
  # Claude looks a session up among those of the folder it runs in. A thread whose project
  # moved to another folder has its session in the old one's: its next message copies the
  # session to the new folder and goes on there.
  use ExUnit.Case, async: false

  alias HalC2.StreamState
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

    World.put_os_env("CLAUDE_CONFIG_DIR", Mc.tmp_dir(context.mc, "claude-moved"))
    World.put_os_env("FAKE_SESSIONS", "1")
    context = World.launch_on(context, @thread, "claudeAgent", "first question")
    World.await_latest_run(context, @thread, "completed")
    World.post_message(context, @thread, "second question")
    await_runs(context, 2)
    %{context: context, session: session(context)}
  end

  test "a rewind after the move resumes at its message, in the copy", %{context: context} do
    head = head(context, 1)
    World.move_project(context)
    context = World.rollback(context, @thread, 1, %{"restoreFiles" => false})
    assert {:ok, _} = context.reply

    assert say(context, "where are we", 3) =~ "resumed at #{head} fork True history False"
  end

  test "a /clear as the first message after the move leaves the conversation behind", %{
    context: context,
    session: session
  } do
    World.move_project(context)
    say(context, "/clear", 3)
    assert session(context) not in [nil, session]
    # Nothing in the new session to go back to.
    assert head(context, 3) == nil
    refute say(context, "where are we", 4) =~ "first question"
  end

  test "a message Claude never got leaves the session to copy", %{
    context: context,
    session: session
  } do
    World.move_project(context)
    World.put_env("FAKE_CLAUDE_RESUME_FAILS", "API Error: 529 Overloaded")
    World.post_message(context, @thread, "where are we")
    World.await_latest_run(context, @thread, "failed")
    assert session(context) == session

    System.delete_env("FAKE_CLAUDE_RESUME_FAILS")
    said = say(context, "where are we", 4)
    assert said =~ "fork True"
    assert said =~ "earlier [first question | second question"
  end

  # What Claude answers `text`, sent as the thread's run `ordinal`.
  defp say(context, text, ordinal) do
    World.post_message(context, @thread, text)
    await_runs(context, ordinal)
    List.last(World.replies(context, @thread))
  end

  defp await_runs(context, ordinal) do
    World.await_value(context, @thread, fn state ->
      state
      |> StreamState.list("run")
      |> Enum.any?(&(&1["ordinal"] == ordinal and &1["status"] == "completed"))
    end)
  end

  defp session(context) do
    [thread] = context |> World.stream(@thread) |> StreamState.list("provider-thread")
    thread["nativeThreadRef"]["nativeId"]
  end

  defp head(context, ordinal) do
    turn =
      context
      |> World.stream(@thread)
      |> StreamState.list("provider-turn")
      |> Enum.find(&(&1["ordinal"] == ordinal))

    get_in(turn, ["nativeTurnRef", "nativeId"])
  end
end
