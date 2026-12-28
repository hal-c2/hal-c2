defmodule HalC2.ClaudeCutReplyTest do
  # The user's steer cuts off what Claude is writing. The cut-off reply read as a finished
  # answer (upstream #34597).
  use ExUnit.Case, async: false

  alias HalC2.StreamState
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  @moduletag :tmp_dir
  @thread "Steered"

  for {how, prompt, text, status} <- [
        {"reported as Claude stopped", "answer halfway", "Half an answer", "interrupted"},
        {"streamed, then reported", "stream halfway", "Half an answer", "interrupted"},
        {"still streaming", "stream halfway, unreported", "Half an answer", "interrupted"},
        {"already whole", "answer, then go on", "A whole answer", "completed"}
      ] do
    test "a steer leaves a reply #{how} #{status}", %{tmp_dir: dir} do
      context =
        %{mc: Mc.start(dir), clients: %{}, projects: %{}, threads: %{}}
        |> World.create_project("shop")
        |> then(&World.put_client(&1, World.client(&1)))
        |> World.fake_providers()
        |> World.launch_on(@thread, "claudeAgent", unquote(prompt))

      run = World.await_running(context, @thread)
      World.await_state(context, @thread, &reply(&1, unquote(text)))

      World.send_turn(context, @thread, "stop there", %{
        "dispatchMode" => %{"type" => "steer_active", "targetRunId" => run["id"]}
      })

      state =
        World.await_state(context, @thread, fn state ->
          match?([%{"status" => "completed"}], StreamState.list(state, "run"))
        end)

      cut = reply(state, unquote(text))
      assert cut["status"] == unquote(status)
      refute cut["streaming"]
      refute StreamState.get(state, "message")[cut["messageId"]]["streaming"]
      assert StreamState.get(state, "node")[cut["nodeId"]]["status"] == unquote(status)
      assert %{"status" => "completed"} = reply(state, "steered: stop there")
    end
  end

  defp reply(state, text) do
    state
    |> StreamState.list("turn-item")
    |> Enum.find(&(&1["type"] == "assistant_message" and &1["text"] =~ text))
  end
end
