defmodule HalC2.CodexAppServerGoneTest do
  # An app-server that exited between turns while its connection still wound down, so the
  # runtime had not heard of it, was taken for a live one: the next turn failed as
  # `turn_start_failed` in place of resuming the thread on a new app-server.
  use ExUnit.Case, async: false

  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  @moduletag :tmp_dir
  @thread "Survey"

  setup %{tmp_dir: dir} do
    context =
      %{mc: Mc.start(dir), clients: %{}, projects: %{}, threads: %{}}
      |> World.create_project("shop")
      |> then(&World.put_client(&1, World.client(&1)))
      |> World.fake_providers()

    World.put_env("FAKE_CODEX_LOG", Path.join(context.mc.home, "codex-requests.log"))
    %{context: context}
  end

  test "a turn sent as the app-server's exit is on its way resumes the thread", %{
    context: context
  } do
    context = World.launch_on(context, @thread, "codex", "hello")
    World.await_runs(context, @thread, ["completed"])
    {runtime, %{conn: conn, native_thread_id: native}} = World.codex_runtime(context, @thread)

    post_as_it_exits(context, conn, "hello again", "config/read")

    World.await_runs(context, @thread, ["completed", "completed"])
    assert {^runtime, %{conn: new}} = World.codex_runtime(context, @thread)
    assert new != conn

    assert [%{"threadId" => ^native, "excludeTurns" => true}] =
             World.codex_requests(context, "thread/resume")

    # The prompt went out once for each run.
    assert [_, _] = World.codex_requests(context, "turn/start")
  end

  test "a left-over turn whose app-server exited does not hold up the next", %{context: context} do
    World.put_app_env(:codex_interrupt_deadline_ms, 100)
    # Codex acknowledges the stop and goes on with the turn.
    World.put_env("FAKE_CODEX_IGNORE_INTERRUPT", "1")
    context = World.launch_on(context, @thread, "codex", "wait for it")
    World.await_latest_run(context, @thread, "running")

    assert {:ok, _} =
             HalC2.Orchestration.dispatch(%{
               "type" => "run.interrupt",
               "threadId" => World.thread_id(context, @thread)
             })

    World.await_runs(context, @thread, ["interrupted"])
    assert {_, %{conn: conn, leftover: %{}}} = World.codex_runtime(context, @thread)

    post_as_it_exits(context, conn, "hello", "turn/interrupt")

    World.await_runs(context, @thread, ["interrupted", "completed"])
    assert {_, %{leftover: nil}} = World.codex_runtime(context, @thread)
  end

  # Posts `text` with the app-server of `conn` killed and its end not handled yet: the
  # connection is held until the runtime has asked it `method`, the turn's first call.
  defp post_as_it_exits(context, conn, text, method) do
    os_pid = HalC2.Subprocess.os_pid(:sys.get_state(conn).sub)
    :sys.suspend(conn)
    {_, 0} = System.cmd("kill", ["-9", Integer.to_string(os_pid)])
    :erlang.trace(conn, true, [:receive])

    posting = Task.async(fn -> World.post_message(context, @thread, text) end)

    assert_receive {:trace, ^conn, :receive, {:"$gen_call", _, {:call, ^method, _}}}, 10_000
    :sys.resume(conn)
    Task.await(posting, 10_000)
  end
end
