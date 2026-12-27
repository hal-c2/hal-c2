defmodule HalC2.ClaudeQuickSteersTest do
  # Two steers the user sends before Claude answers the first each cut a part of the turn
  # short. The second part's end read as the turn's: the run ended interrupted while Claude
  # went on answering.
  use ExUnit.Case, async: false

  alias HalC2.StreamState
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  @moduletag :tmp_dir
  @thread "Steered"

  test "a turn steered twice before Claude read either goes on to its answer", %{tmp_dir: dir} do
    context =
      %{mc: Mc.start(dir), clients: %{}, projects: %{}, threads: %{}}
      |> World.create_project("shop")
      |> then(&World.put_client(&1, World.client(&1)))
      |> World.fake_providers()
      |> World.launch_on(@thread, "claudeAgent", "wait for me")

    run = World.await_running(context, @thread)
    World.await_provider_log(context, "claude", &(get_in(&1, ["in", "type"]) == "user"))

    [%{"pid" => pid} | _] =
      context
      |> World.provider_log("claude")
      |> Enum.reverse()
      |> Enum.filter(&Map.has_key?(&1, "argv"))

    # Claude reads both steers only after the MC sent them.
    {_, 0} = System.cmd("kill", ["-STOP", to_string(pid)])
    on_exit(fn -> System.cmd("kill", ["-CONT", to_string(pid)], stderr_to_stdout: true) end)

    for text <- ["first, and keep going", "second"] do
      World.send_turn(context, @thread, text, %{
        "dispatchMode" => %{"type" => "steer_active", "targetRunId" => run["id"]}
      })
    end

    {_, 0} = System.cmd("kill", ["-CONT", to_string(pid)])

    state =
      World.await_state(context, @thread, fn state ->
        match?([%{"status" => status}] when status != "running", StreamState.list(state, "run"))
      end)

    assert [%{"status" => "completed"}] = StreamState.list(state, "run")

    assert Enum.any?(StreamState.list(state, "message"), &(&1["text"] =~ "steered: second"))
  end
end
