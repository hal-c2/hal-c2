defmodule HalC2.CodexUnreadSteersTest do
  # hal-c2#3331: Codex holds a steer it accepted until its turn's next step records it
  # as a `userMessage`, and a stop before that drops it. The stopped turn quotes each
  # steer Codex never recorded, and only those.
  use ExUnit.Case, async: false

  alias HalC2.StreamState
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  @moduletag :tmp_dir
  @thread "Steered"

  setup %{tmp_dir: dir} do
    context =
      %{mc: Mc.start(dir), clients: %{}, projects: %{}, threads: %{}}
      |> World.create_project("shop")
      |> then(&World.put_client(&1, World.client(&1)))
      |> World.fake_providers()
      |> World.launch_on(@thread, "codex", "wait for me")

    World.await_running(context, @thread)

    # The fake accepts each steer and leaves it pending: the test plays Codex reading one.
    gate = Path.join(context.mc.home, "gate")
    File.mkdir_p!(gate)
    File.touch!(Path.join(gate, "queue-steer"))
    {:ok, context: context}
  end

  test "a stop quotes the steers Codex never recorded", %{context: context} do
    context = steer(context, "read this one") |> steer("use the staging database")
    {pid, runtime} = World.codex_runtime(context, @thread)

    World.codex_notify(context, @thread, "item/completed", %{
      "threadId" => runtime.native_thread_id,
      "turnId" => runtime.turn.native_turn_id,
      "item" => %{
        "type" => "userMessage",
        "id" => "user-steer-1",
        "content" => [%{"type" => "text", "text" => "read this one"}]
      }
    })

    :ok = GenServer.call(pid, :settle)
    stop(context)

    assert [notice] = notices(context)
    assert notice["title"] == "Codex never read your steer"
    assert notice["message"] =~ ~s("use the staging database")
    refute notice["message"] =~ "read this one"
  end

  # The turn's own prompt is echoed as a `userMessage` too; it never takes in a steer
  # that happens to carry the same input.
  test "the turn's own prompt echo does not take in a steer with the same text",
       %{context: context} do
    context = steer(context, "wait for me")
    {pid, runtime} = World.codex_runtime(context, @thread)

    echo = fn ->
      World.codex_notify(context, @thread, "item/completed", %{
        "threadId" => runtime.native_thread_id,
        "turnId" => runtime.turn.native_turn_id,
        "item" => %{
          "type" => "userMessage",
          "id" => "user-echo",
          "content" => [%{"type" => "text", "text" => "wait for me"}]
        }
      })

      :ok = GenServer.call(pid, :settle)
    end

    echo.()
    assert [_] = :sys.get_state(pid).turn.unread_steers
    echo.()
    assert [] = :sys.get_state(pid).turn.unread_steers
  end

  test "a turn that ends on its own says nothing of its steers", %{context: context} do
    context = steer(context, "use the staging database")
    World.complete_codex_turn(context, @thread)
    World.await_runs(context, @thread, ["completed"])

    assert notices(context) == []
  end

  defp steer(context, text) do
    World.post_message(context, @thread, text, %{
      "dispatchMode" => %{"type" => "start_immediately"}
    })
  end

  defp stop(context) do
    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "run.interrupt",
        "commandId" => "cmd-stop",
        "threadId" => World.thread_id(context, @thread)
      })

    World.await_runs(context, @thread, ["interrupted"])
  end

  defp notices(context) do
    context
    |> World.state(@thread)
    |> StreamState.list("turn-item")
    |> Enum.filter(&(&1["type"] == "system_notice"))
  end
end
