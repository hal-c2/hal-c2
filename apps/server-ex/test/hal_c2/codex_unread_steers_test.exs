defmodule HalC2.CodexUnreadSteersTest do
  # hal-c2#3331: Codex holds a steer it accepted until its turn's next step records it
  # as a `userMessage`, and a stop or a failure before that drops it. The turn quotes
  # each steer Codex never recorded, and only those.
  use ExUnit.Case, async: false

  alias HalC2.StreamState
  alias HalC2.Test.GoneAtSend
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  @moduletag :tmp_dir
  @thread "Steered"

  setup %{tmp_dir: dir} do
    # Held far off: a test lets an overloaded turn's retry go itself.
    World.put_app_env(:codex_overload_retry_ms, 3_600_000)
    # While this file exists, Codex refuses to start a turn.
    World.put_os_env("FAKE_CODEX_REFUSE_START", Path.join(dir, "refuse-start"))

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

  # hal-c2#3437: a turn that fails for good drops them as a stopped one does.
  test "a failed turn quotes the steers Codex never recorded", %{context: context} do
    context = steer(context, "read this one") |> steer("use the staging database")
    take_in(context, "read this one")
    fail(context)

    assert [notice] = notices(context)
    assert notice["title"] == "Codex never read your steer"

    assert notice["message"] ==
             ~s(The turn failed before Codex read "use the staging database". ) <>
               "Send it again if you still need it."
  end

  test "a failed turn whose steers Codex recorded says nothing of them", %{context: context} do
    context = steer(context, "read this one")
    take_in(context, "read this one")
    fail(context)

    assert notices(context) == []
  end

  # hal-c2#3402: an overloaded turn drops the steers Codex never took in, so the retry
  # carries them, and a retry that completes has not lost them.
  test "the retry of an overloaded turn carries the steers Codex never recorded",
       %{context: context} do
    context = steer(context, "wait, read this one") |> steer("wait, use the staging database")
    take_in(context, "wait, read this one")
    overload(context)

    assert input_of_retry(context) == [
             %{"type" => "text", "text" => "wait, use the staging database"}
           ]

    {_, runtime} = World.codex_runtime(context, @thread)
    assert runtime.turn.unread_steers == []
    stop(context)
    assert notices(context) == []
  end

  test "a retry Codex refuses to start quotes the steers it carried",
       %{context: context, tmp_dir: dir} do
    context = steer(context, "wait, use the staging database")
    overload(context)
    File.write!(Path.join(dir, "refuse-start"), "")
    release(context)
    World.await_runs(context, @thread, ["failed"])

    assert [notice] = notices(context)
    assert notice["message"] =~ ~s("wait, use the staging database")
  end

  # hal-c2#4054: the app-server ended while the retry waited, and the runtime had not
  # heard of it.
  test "a retry whose app-server has ended fails the turn, quoting the steers it carried",
       %{context: context} do
    context = steer(context, "wait, use the staging database")
    overload(context)
    {pid, %{conn: conn}} = World.codex_runtime(context, @thread)
    os_pid = HalC2.Subprocess.os_pid(:sys.get_state(conn).sub)
    GoneAtSend.at_write(conn, "turn/start", GoneAtSend.finish(os_pid))
    release(context)
    World.await_runs(context, @thread, ["failed"])

    assert [notice] = notices(context)
    assert notice["message"] =~ ~s("wait, use the staging database")

    World.post_message(context, @thread, "hello again")
    World.await_runs(context, @thread, ["failed", "completed"])
    assert {^pid, _} = World.codex_runtime(context, @thread)
  end

  defp take_in(context, text) do
    {pid, runtime} = World.codex_runtime(context, @thread)

    World.codex_notify(context, @thread, "item/completed", %{
      "threadId" => runtime.native_thread_id,
      "turnId" => runtime.turn.native_turn_id,
      "item" => %{
        "type" => "userMessage",
        "id" => "user-#{System.unique_integer([:positive])}",
        "content" => [%{"type" => "text", "text" => text}]
      }
    })

    :ok = GenServer.call(pid, :settle)
  end

  # Codex ends the running turn as overloaded; the runtime holds the run to retry it.
  defp overload(context) do
    {pid, runtime} = World.codex_runtime(context, @thread)

    World.codex_notify(context, @thread, "turn/completed", %{
      "threadId" => runtime.native_thread_id,
      "turn" => %{
        "id" => runtime.turn.native_turn_id,
        "status" => "failed",
        "error" => %{"message" => "at capacity", "codexErrorInfo" => "serverOverloaded"}
      }
    })

    :ok = GenServer.call(pid, :settle)
    assert %{overload: %{hold: hold}} = :sys.get_state(pid)
    assert hold != nil
  end

  # Codex ends the running turn failed, for a reason other than an overload.
  defp fail(context) do
    {pid, runtime} = World.codex_runtime(context, @thread)

    World.codex_notify(context, @thread, "turn/completed", %{
      "threadId" => runtime.native_thread_id,
      "turn" => %{
        "id" => runtime.turn.native_turn_id,
        "status" => "failed",
        "error" => %{"message" => "Something went wrong."}
      }
    })

    :ok = GenServer.call(pid, :settle)
    World.await_runs(context, @thread, ["failed"])
  end

  # The wait before the retry runs out, as its timer would.
  defp release(context) do
    {pid, %{overload: %{hold: hold}}} = World.codex_runtime(context, @thread)
    send(pid, {:overload_retry, hold})
    :ok = GenServer.call(pid, :settle)
  end

  defp input_of_retry(context) do
    release(context)

    starts =
      for %{"in" => %{"method" => "turn/start", "params" => params}} <-
            World.provider_log(context, "codex"),
          do: params["input"]

    assert [_first, retry] = starts
    retry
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
