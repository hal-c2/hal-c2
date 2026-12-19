defmodule HalC2.CodexQuestionIdsTest do
  # Codex matches answers to its questions by id, byte for byte (upstream #35886):
  # clients see the id trimmed, and the MC answers under Codex's own.
  use ExUnit.Case, async: false

  alias HalC2.StreamState
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  @moduletag :tmp_dir
  @thread "Survey"

  # Regression: the answer went back under the trimmed id, which Codex did not ask.
  test "an answer reaches Codex under the question's own id, spaces included",
       %{tmp_dir: dir} do
    context =
      %{mc: Mc.start(dir), clients: %{}, projects: %{}, threads: %{}}
      |> World.create_project("shop")
      |> then(&World.put_client(&1, World.client(&1)))
      |> World.fake_providers()
      |> World.launch_on(@thread, "codex", ~s(ask under the id " choice "))

    request = World.await_request(context, @thread)

    assert %{"questions" => [%{"id" => "choice"}]} =
             StreamState.list(World.stream(context, @thread), "turn-item")
             |> Enum.find(&(&1["requestId"] == request["id"]))

    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "runtime-request.respond",
        "threadId" => World.thread_id(context, @thread),
        "requestId" => request["id"],
        "answers" => %{"choice" => "Red"}
      })

    World.await_runs(context, @thread, ["completed"])

    reply =
      World.await_provider_log(context, "codex", &(get_in(&1, ["in", "id"]) == "input-1"))

    assert get_in(reply, ["in", "result", "answers"]) == %{" choice " => %{"answers" => ["Red"]}}
  end
end
