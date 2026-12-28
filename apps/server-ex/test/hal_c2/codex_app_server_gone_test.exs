defmodule HalC2.CodexAppServerGoneTest do
  # An app-server that exited between turns while its connection still wound down, so the
  # runtime had not heard of it, was taken for a live one: the next turn failed as
  # `turn_start_failed` in place of resuming the thread on a new app-server.
  use ExUnit.Case, async: false

  alias HalC2.Codex.ChatGpt
  alias HalC2.Orchestration.{ContinuationRetry, IdleSessions}
  alias HalC2.Test.GoneAtSend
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

  # The app-server holds the login it started with, so it went on with the account HAL-C2
  # connected although the user had chosen the Codex CLI's.
  test "a turn after the instance changed whose login it uses runs on a new app-server", %{
    context: context
  } do
    sign_in = &World.put_settings(&1, %{"providers" => %{"codex" => %{"setupMode" => &2}}})
    context = context |> sign_in.("managed") |> World.launch_on(@thread, "codex", "hello")
    World.await_runs(context, @thread, ["completed"])
    {runtime, %{conn: conn}} = World.codex_runtime(context, @thread)

    context = sign_in.(context, "existing")
    World.post_message(context, @thread, "hello again")
    World.await_runs(context, @thread, ["completed", "completed"])
    assert {^runtime, %{conn: new}} = World.codex_runtime(context, @thread)
    assert new != conn

    # Nothing changed since: the next turn keeps it.
    World.post_message(context, @thread, "and again")
    World.await_runs(context, @thread, ["completed", "completed", "completed"])
    assert {^runtime, %{conn: ^new}} = World.codex_runtime(context, @thread)
  end

  # A session a sign-in could not stop ran the next turn on the account before, though the
  # sign-in had said it succeeded.
  test "a turn after a new ChatGPT login runs on it, whatever became of the session's release",
       %{context: context} do
    World.put_env("FAKE_CODEX_CHATGPT", "1")
    setting = %{"providers" => %{"codex" => %{"setupMode" => "managed"}}}
    context = World.put_settings(context, setting)
    :ok = sign_in("first@example.com")
    context = World.launch_on(context, @thread, "codex", "say the sign-in after gate first")
    World.await_runs(context, @thread, ["running"])
    {runtime, %{conn: conn}} = World.codex_runtime(context, @thread)

    # The new login comes mid-turn, and what was to stop the session at its end is lost.
    :ok = sign_in("second@example.com")
    thread_id = World.thread_id(context, @thread)
    assert {_, _, [^runtime], _} = mark = IdleSessions.marked(thread_id)
    :ok = IdleSessions.unmark(mark)
    context = World.open_gate(context, "first")
    World.await_runs(context, @thread, ["completed"])
    assert {^runtime, %{conn: ^conn}} = World.codex_runtime(context, @thread)

    context = World.open_gate(context, "second")
    World.post_message(context, @thread, "say the sign-in after gate second")
    World.await_runs(context, @thread, ["completed", "completed"])

    assert World.replies(context, @thread) == [
             "signed in as first@example.com with fake-access-1",
             "signed in as second@example.com with fake-access-1"
           ]

    # Codex renews the token of the login it holds: that is no new login.
    {^runtime, %{conn: new}} = World.codex_runtime(context, @thread)
    assert new != conn
    context = context |> World.open_gate("token-expired") |> World.open_gate("third")
    World.post_message(context, @thread, "say the sign-in after gate third")
    World.await_runs(context, @thread, ["completed", "completed", "completed"])

    assert List.last(World.replies(context, @thread)) ==
             "signed in as second@example.com with fake-access-2"

    assert {^runtime, %{conn: ^new}} = World.codex_runtime(context, @thread)
  end

  # As `HalC2.ProviderAuth` keeps a finished sign-in, which ran in a home of its own.
  defp sign_in(email) do
    home = ChatGpt.home("codex") <> ".sign-in"
    File.mkdir_p!(home)

    File.write!(
      Path.join(home, "auth.json"),
      JSON.encode!(%{
        "auth_mode" => "chatgpt",
        "tokens" => %{"refresh_token" => "fake", "access_token" => "fake-access-1"},
        "fake_account" => %{"email" => email, "planType" => "pro"}
      })
    )

    account = %{"type" => "chatgpt", "email" => email, "planType" => "pro"}
    nil = ChatGpt.signed_in("codex", %{home: home, account: account, first?: false})
    :ok
  end

  test "a left-over turn whose app-server exited does not hold up the next", %{context: context} do
    World.put_app_env(:codex_interrupt_deadline_ms, 100)
    # Codex acknowledges the stop, one no user waits on, and goes on with the turn.
    World.put_env("FAKE_CODEX_IGNORE_INTERRUPT", "1")
    context = World.launch_on(context, @thread, "codex", "wait for it")
    run = World.await_latest_run(context, @thread, "running")["id"]
    :ok = HalC2.Codex.ThreadRuntime.interrupt(World.thread_id(context, @thread), run)

    World.await_runs(context, @thread, ["interrupted"])
    assert {_, %{conn: conn, leftover: %{}}} = World.codex_runtime(context, @thread)

    post_as_it_exits(context, conn, "hello", "turn/interrupt")

    World.await_runs(context, @thread, ["interrupted", "completed"])
    assert {_, %{leftover: nil}} = World.codex_runtime(context, @thread)
  end

  test "a restart's continuation no new app-server could take waits, and goes out once", %{
    context: context
  } do
    context = World.launch_on(context, @thread, "codex", "hello")
    [first] = context |> World.await_runs(@thread, ["completed"]) |> HalC2.StreamState.list("run")
    {_, %{conn: conn}} = World.codex_runtime(context, @thread)

    World.update_settings(context, %{
      "projectSettingsOverrides" => %{
        World.project(context, "shop").id => %{"continueThreadsAfterServerUpdate" => true}
      }
    })

    # The app-server that replaces it cannot resume the thread for now.
    refusal = Path.join(context.mc.home, "codex-refuse")
    File.write!(refusal, "Codex is busy.")
    World.put_env("FAKE_CODEX_REFUSE_OPEN", refusal)
    World.put_env("FAKE_CODEX_REFUSE_CODE", "-32603")
    World.put_os_env("FAKE_CODEX_INPUT_LOG", Path.join(context.mc.home, "codex-inputs.jsonl"))
    continuation = %{"messageId" => "message:restart-continuation:#{first["id"]}"}
    post_as_it_exits(context, conn, "Go on.", "config/read", continuation)

    failed = World.await_latest_run(context, @thread, "failed")
    assert failed["failure"] =~ "HAL-C2 tries again in 1 minute."
    assert [_hello] = World.codex_requests(context, "turn/start")

    File.rm!(refusal)
    :ok = HalC2.Streams.flush_shell(World.thread_id(context, @thread))
    due = HalC2.Projection.JS.epoch_ms(failed["completedAt"]) + 60_000
    assert %{sent: [_]} = ContinuationRetry.sweep(due)

    World.await_runs(context, @thread, ["completed", "failed", "completed"])
    assert [_hello, _again] = World.codex_requests(context, "turn/start")

    # The run it is asked again in is not handed the failed one's text besides, nor is the
    # next (hal-c2#4185).
    World.post_message(context, @thread, "hello again")
    World.await_runs(context, @thread, ["completed", "failed", "completed", "completed"])
    inputs = context |> World.provider_inputs(".whole") |> Enum.map_join("\n", &JSON.encode!/1)
    assert [_before, _after] = String.split(inputs, "Go on.")
  end

  # hal-c2#4054: the app-server answered the turn's first call and ended before the call
  # that starts it.
  for {how, what} <- [write: "as turn/start is written", answer: "before turn/start is sent"] do
    test "a turn whose app-server ends #{what} goes on on a new one", %{context: context} do
      context = World.launch_on(context, @thread, "codex", "hello")
      World.await_runs(context, @thread, ["completed"])
      {runtime, %{conn: conn, native_thread_id: native}} = World.codex_runtime(context, @thread)

      end_app_server(unquote(how), runtime, conn)
      World.post_message(context, @thread, "hello again")

      World.await_runs(context, @thread, ["completed", "completed"])
      assert {^runtime, %{conn: new}} = World.codex_runtime(context, @thread)
      assert new != conn
      assert [%{"threadId" => ^native}] = World.codex_requests(context, "thread/resume")
      assert [_, _] = World.codex_requests(context, "turn/start")
    end
  end

  test "a new app-server that ends as it opens the thread is replaced once", %{context: context} do
    exit_at(context, "thread/start", 1)
    context = World.launch_on(context, @thread, "codex", "hello")
    World.await_runs(context, @thread, ["completed"])
    assert [_, _] = World.codex_requests(context, "thread/start")
    {runtime, _} = World.codex_runtime(context, @thread)

    :ok = GenServer.call(runtime, :release)
    exit_at(context, "thread/resume", 1)
    World.post_message(context, @thread, "hello again")
    World.await_runs(context, @thread, ["completed", "completed"])
    assert [_, _] = World.codex_requests(context, "thread/resume")
    assert [_, _] = World.codex_requests(context, "turn/start")
  end

  test "an app-server that ends every time fails the turn after the one retry", %{
    context: context
  } do
    context = World.launch_on(context, @thread, "codex", "hello")
    World.await_runs(context, @thread, ["completed"])
    {runtime, _} = World.codex_runtime(context, @thread)
    :ok = GenServer.call(runtime, :release)

    exit_at(context, "thread/resume", 100)
    World.post_message(context, @thread, "hello again")
    World.await_runs(context, @thread, ["completed", "failed"])

    assert %{"failure" => failure} = World.latest_run(context, @thread)
    assert failure =~ "The provider stopped while starting the turn."
    assert failure =~ "the disk is full"
    assert [_, _] = World.codex_requests(context, "thread/resume")
    assert [_hello] = World.codex_requests(context, "turn/start")
    assert {runtime, %{conn: nil, turn: nil}} = World.codex_runtime(context, @thread)

    exit_at(context, "thread/resume", 0)
    World.post_message(context, @thread, "hello once more")
    World.await_runs(context, @thread, ["completed", "failed", "completed"])
    assert {^runtime, _} = World.codex_runtime(context, @thread)
  end

  test "a turn Codex may have taken is never sent again", %{context: context} do
    # Told at its launch where to look.
    exit_at(context, "turn/start", 0)
    context = World.launch_on(context, @thread, "codex", "hello")
    World.await_runs(context, @thread, ["completed"])
    {runtime, _} = World.codex_runtime(context, @thread)

    exit_at(context, "turn/start", 1)
    World.post_message(context, @thread, "hello again")
    World.await_runs(context, @thread, ["completed", "failed"])
    assert World.latest_run(context, @thread)["failure"] =~ "the disk is full"
    assert [_hello, _again] = World.codex_requests(context, "turn/start")
    assert [] = World.codex_requests(context, "thread/resume")

    World.post_message(context, @thread, "hello once more")
    World.await_runs(context, @thread, ["completed", "failed", "completed"])
    assert {^runtime, _} = World.codex_runtime(context, @thread)
  end

  test "a fork whose app-server ends as it branches is branched on a new one", %{
    context: context
  } do
    context = World.launch_on(context, @thread, "codex", "hello")
    World.await_runs(context, @thread, ["completed"])
    exit_at(context, "thread/fork", 1)
    context = World.fork(context, @thread, 1, "Branch")

    World.post_message(context, "Branch", "hello from the branch")
    World.await_latest_run(context, "Branch", "completed")
    assert [_, _] = World.codex_requests(context, "thread/fork")
    assert [_, _] = World.codex_requests(context, "turn/start")
    # Its source's conversation, not a new one handed the transcript.
    assert [_hello] = World.codex_requests(context, "thread/start")
  end

  test "a stop pressed as the app-server ends stops the turn, on no new app-server", %{
    context: context
  } do
    context = World.launch_on(context, @thread, "codex", "hello")
    World.await_runs(context, @thread, ["completed"])
    {runtime, %{conn: conn}} = World.codex_runtime(context, @thread)
    kill = GoneAtSend.finish(os_pid(conn))
    thread_id = World.thread_id(context, @thread)
    test = self()

    GoneAtSend.at_write(conn, "turn/start", fn ->
      send(test, {:sending, self()})

      receive do
        :stopped -> kill.()
      end
    end)

    posting = Task.async(fn -> World.post_message(context, @thread, "never sent") end)
    assert_receive {:sending, ^conn}, 10_000

    stopping =
      Task.async(fn ->
        HalC2.Orchestration.dispatch(%{"type" => "run.interrupt", "threadId" => thread_id})
      end)

    World.await_state(context, @thread, fn state ->
      state
      |> HalC2.StreamState.list("turn-item")
      |> Enum.any?(&(&1["type"] == "run_interrupt_request"))
    end)

    send(conn, :stopped)
    Task.await(posting, 10_000)
    # Whether or not it found the turn running still, it stopped it.
    Task.await(stopping, 10_000)
    World.await_runs(context, @thread, ["completed", "interrupted"])
    assert [_hello] = World.codex_requests(context, "turn/start")
    assert [] = World.codex_requests(context, "thread/resume")
    assert {^runtime, _} = World.codex_runtime(context, @thread)
  end

  test "a goal whose app-server ends before it is set is set on a new one", %{context: context} do
    context = World.launch_on(context, @thread, "codex", "hello")
    World.await_runs(context, @thread, ["completed"])
    {runtime, %{conn: conn}} = World.codex_runtime(context, @thread)

    GoneAtSend.at_write(conn, "thread/goal/set", GoneAtSend.finish(os_pid(conn)))
    World.post_message(context, @thread, "/goal ship the fix")

    World.await_state(context, @thread, fn _state ->
      World.codex_requests(context, "thread/goal/set") != []
    end)

    # The goal's text goes out once; what follows it only sets it going.
    assert [%{"objective" => "ship the fix"} | set_going] =
             World.codex_requests(context, "thread/goal/set")

    refute Enum.any?(set_going, & &1["objective"])
    assert [_] = World.codex_requests(context, "thread/resume")
    assert {^runtime, _} = World.codex_runtime(context, @thread)
    refute World.latest_run(context, @thread)["status"] == "failed"
  end

  test "a steer the ended app-server never got becomes the next turn", %{context: context} do
    context = World.launch_on(context, @thread, "codex", "wait for me")
    World.await_running(context, @thread)
    {_runtime, %{conn: conn}} = World.codex_runtime(context, @thread)

    GoneAtSend.at_write(conn, "turn/steer", GoneAtSend.finish(os_pid(conn)))
    steer(context, "hello from the steer")

    World.await_runs(context, @thread, ["failed", "completed"])
    assert [] = World.codex_requests(context, "turn/steer")
    assert [_wait, _steer] = World.codex_requests(context, "turn/start")
    assert [_, _] = user_messages(context)
  end

  test "a steer the ended app-server may have taken stays in its turn", %{context: context} do
    exit_at(context, "turn/steer", 1)
    context = World.launch_on(context, @thread, "codex", "wait for me")
    World.await_running(context, @thread)

    steer(context, "hello from the steer")

    state = World.await_runs(context, @thread, ["failed"])
    assert [_] = World.codex_requests(context, "turn/steer")
    assert [_wait] = World.codex_requests(context, "turn/start")
    assert [_, _] = user_messages(context)

    # Sent again only by the user, whom the thread tells.
    assert [notice] =
             state
             |> HalC2.StreamState.list("turn-item")
             |> Enum.filter(&(&1["type"] == "system_notice"))

    assert notice["message"] =~ "hello from the steer"
  end

  test "a durable app-server that ended unheard of is replaced too", %{context: context} do
    HalC2.Test.Env.put_app(:durable_programs, true)
    HalC2.Test.Env.put_app(:durable_look_seconds, 1)
    context = World.launch_on(context, @thread, "codex", "hello")
    World.await_runs(context, @thread, ["completed"])

    for {method, sent} <- [{"turn/start", 2}, {"config/read", 3}] do
      {_runtime, %{conn: conn}} = World.codex_runtime(context, @thread)
      GoneAtSend.at_write(conn, method, GoneAtSend.finish(program_pid(context)))
      World.post_message(context, @thread, "hello again")
      World.await_runs(context, @thread, List.duplicate("completed", sent))
      assert length(World.codex_requests(context, "turn/start")) == sent
    end

    # Its program ends with the test, not at the watcher's next look.
    {runtime, %{conn: conn}} = World.codex_runtime(context, @thread)
    ref = Process.monitor(conn)
    GenServer.stop(runtime, :shutdown)
    assert_receive {:DOWN, ^ref, _, _, _}, 5_000
  end

  defp steer(context, text) do
    World.post_message(context, @thread, text, %{
      "dispatchMode" => %{"type" => "start_immediately"}
    })
  end

  defp user_messages(context) do
    context
    |> World.entities(@thread, "message")
    |> Enum.filter(&(&1["role"] == "user"))
  end

  defp os_pid(conn), do: HalC2.Subprocess.os_pid(:sys.get_state(conn).sub)

  # The last app-server's own process: a durable one's `os_pid/1` is its shim's.
  defp program_pid(context) do
    context |> World.provider_log("codex") |> Enum.flat_map(&List.wrap(&1["pid"])) |> List.last()
  end

  defp end_app_server(:write, _runtime, conn),
    do: GoneAtSend.at_write(conn, "turn/start", GoneAtSend.finish(os_pid(conn)))

  defp end_app_server(:answer, runtime, conn),
    do: GoneAtSend.after_answer(runtime, conn, "config/read", GoneAtSend.finish(os_pid(conn)))

  # The next `times` app-servers asked for `method` exit as it arrives.
  defp exit_at(context, method, times) do
    path = Path.join(context.mc.home, "codex-exit-at.json")
    said = %{"method" => method, "times" => times, "says" => "the disk is full"}
    File.write!(path, JSON.encode!(said))
    World.put_env("FAKE_CODEX_EXIT_AT", path)
  end

  # Posts `text` with the app-server of `conn` killed and its end not handled yet: the
  # connection is held until the runtime has asked it `method`, the turn's first call.
  defp post_as_it_exits(context, conn, text, method, extra \\ %{}) do
    os_pid = HalC2.Subprocess.os_pid(:sys.get_state(conn).sub)
    :sys.suspend(conn)
    {_, 0} = System.cmd("kill", ["-9", Integer.to_string(os_pid)])
    :erlang.trace(conn, true, [:receive])

    posting = Task.async(fn -> World.post_message(context, @thread, text, extra) end)

    assert_receive {:trace, ^conn, :receive, {:"$gen_call", _, {:call, ^method, _}}}, 10_000
    :sys.resume(conn)
    Task.await(posting, 10_000)
  end
end
