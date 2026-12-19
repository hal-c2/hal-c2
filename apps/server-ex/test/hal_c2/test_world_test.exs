defmodule HalC2.Test.WorldTest do
  # The scenario World's own fixtures: the fake provider CLIs it writes and its waits
  # on a thread's stream.
  use ExUnit.Case, async: false

  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    context =
      %{mc: Mc.start(dir), clients: %{}, projects: %{}, threads: %{}}
      |> World.create_project("shop")
      |> then(&World.put_client(&1, World.client(&1)))
      |> World.fake_providers()

    {:ok, context: context}
  end

  # A test's tmp dir holds its name, and the fakes' scripts hold paths under it
  # (hal-c2/hal-c2#2977). One quote, as two would close each other.
  test "the fake providers run in a directory named with one ' in it", %{
    context: context,
    tmp_dir: dir
  } do
    assert dir =~ "'"

    context =
      context
      |> World.launch_on("Claude", "claudeAgent", "hello")
      |> World.launch_on("Codex", "codex", "hello")

    World.await_runs(context, "Claude", ["completed"])
    World.await_runs(context, "Codex", ["completed"])

    assert {"2.1.0 (Claude Code)\n", 0} = System.cmd(context.fakes.claude, ["--version"])
    assert {"codex-cli 0.160.0\n", 0} = System.cmd(context.fakes.codex, ["--version"])
    assert {_, 0} = System.cmd(context.fakes.codex, ["update"])
    assert {"codex-cli 9.9.9\n", 0} = System.cmd(context.fakes.codex, ["--version"])
  end

  # hal-c2/hal-c2#2978: each pass used to subscribe again, and the replay that sent
  # woke the wait again, until the test's own timeout.
  test "a wait that never comes true fails at its deadline, saying what it waited on", %{
    context: context
  } do
    context = World.launch_on(context, "Build", "claudeAgent", "hello")
    World.await_runs(context, "Build", ["completed"])
    checks = :counters.new(1, [])

    error =
      assert_raise ExUnit.AssertionError, fn ->
        World.await_value(
          context,
          "Build",
          fn _state ->
            :counters.add(checks, 1, 1)
            # Steps read the stream inside their waits, which subscribes the test too.
            World.runs(context, "Build")
            nil
          end,
          200
        )
      end

    assert error.message =~ "Build's stream never got there in 200 ms waiting on"
    assert error.message =~ inspect(__MODULE__)
    assert error.message =~ ~s(it last gave nil; runs: ["completed"])

    # Woken by the stream's own commits (a checkpoint may still land), not by itself.
    assert :counters.get(checks, 1) < 10
  end
end
