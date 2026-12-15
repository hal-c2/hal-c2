defmodule HalC2.Steps.Providers.CodexRuntime do
  @moduledoc """
  More steps for `features/providers/codex.feature`: the app-server's wire and life
  (killed, wedged, closed), retries and what the runtime makes of Codex's items. They
  run on `fake_codex.py` as `HalC2.Steps.Providers.Codex` does.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.JsonRpc.Connection
  alias HalC2.StreamState
  alias HalC2.Test.Mc.World

  @thread "Codex work"

  # --- a killed app-server ----------------------------------------------------------------

  step "the Codex app-server was killed by a signal", context do
    context = context |> World.fake_providers() |> World.launch_on(@thread, "codex", "hello")
    World.await_runs(context, @thread, ["completed"])
    {pid, runtime} = World.codex_runtime(context, @thread)
    conn = runtime.conn
    kill_and_await(pid, conn)
    Map.put(context, :killed_conn, conn)
  end

  step "a thread's Codex app-server is running", context do
    context = context |> World.fake_providers() |> World.launch_on(@thread, "codex", "hello")
    World.await_runs(context, @thread, ["completed"])
    {_, runtime} = World.codex_runtime(context, @thread)
    Map.put(context, :killed_conn, runtime.conn)
  end

  # The same path, another file: as a package manager replaces it in place.
  step "the codex command is upgraded", context do
    [codex | _] = Application.get_env(:hal_c2, :codex_command)
    # Only the fake `fake_providers/2` wrote in the MC's home, never a file of the host's.
    assert String.starts_with?(codex, context.mc.home)
    File.write!(codex, "\n# upgraded\n", [:append])
    context
  end

  step ~r/^the user (?<action>sends a follow-up on a thread that used Codex|starts a new Codex thread|delegates a task to Codex)$/,
       %{args: [action]} = context do
    case action do
      "sends a follow-up on a thread that used Codex" ->
        context |> World.post_message(@thread, "hello") |> Map.put(:turn_thread, @thread)

      "starts a new Codex thread" ->
        context |> World.launch_on("Second", "codex", "hello") |> Map.put(:turn_thread, "Second")

      "delegates a task to Codex" ->
        input = %{
          "task" => "hello",
          "mode" => "async",
          "target" => %{"providerInstanceId" => "codex"}
        }

        # Only a thread with a run going can delegate; the tools find it through its
        # sidebar row.
        context = World.launch_on(context, "Lead", "codex", "wait")
        World.await_running(context, "Lead")
        :ok = HalC2.Shell.subscribe(self())
        World.await_row(World.thread_id(context, "Lead"), & &1)

        assert {:ok, %{"taskId" => task_id}} =
                 World.mcp_tool(context, "Lead", "delegate_task", input, "codex")

        state = World.await_state(context, "Lead", &StreamState.get(&1, "subagent")[task_id])
        child = StreamState.get(state, "subagent")[task_id]["childThreadId"]
        :ok = HalC2.Streams.subscribe(child, self(), nil)

        context
        |> put_in([:threads, "Delegated"], child)
        |> Map.put(:turn_thread, "Delegated")
    end
  end

  step "a new Codex app-server is started", context do
    title = context.turn_thread
    statuses = if title == @thread, do: ["completed", "completed"], else: ["completed"]
    World.await_runs(context, title, statuses, 10_000)
    {_, runtime} = World.codex_runtime(context, title)
    assert is_pid(runtime.conn) and runtime.conn != context.killed_conn

    # A new thread's runtime starts its own app-server, so the check above holds for it
    # anyway. What would show the killed one shared is a runtime still holding it:
    # every Codex runtime, the killed thread's included, has let it go.
    refute Process.alive?(context.killed_conn)

    for {_, pid, _, _} <- DynamicSupervisor.which_children(HalC2.Codex.Supervisor),
        is_pid(pid),
        do: refute(:sys.get_state(pid).conn == context.killed_conn)

    context
  end

  # --- an app-server that stops taking input ---------------------------------------------

  step "the Codex app-server stops accepting input but keeps its output open", context do
    {_, runtime} = World.codex_runtime(context, @thread)
    conn = runtime.conn
    # An app-server the MC owns directly: a durable one's input is a FIFO whose writes
    # never fail (hal-c2#1379).
    assert :sys.get_state(conn).sub.durable == nil
    open = Task.async(fn -> Connection.call(conn, "test/hang", %{}, 30_000) end)
    World.await_provider_log(context, "codex", &(get_in(&1, ["in", "method"]) == "test/hang"))
    {:ok, _} = Connection.call(conn, "test/deaf", %{})
    # The next thing written to it, as a steer or an answer would be.
    later = Task.async(fn -> Connection.call(conn, "test/hang", %{}, 30_000) end)
    Map.merge(context, %{open_call: open, later_call: later, killed_conn: conn})
  end

  step "the turn fails with the write error instead of waiting", context do
    assert {:error, %{"message" => message}} = Task.await(context.later_call, 5_000)
    assert message =~ "stopped taking input"
    state = World.await_runs(context, @thread, ["failed"])
    assert Enum.any?(StreamState.list(state, "provider-session"), &(&1["lastError"] == message))
    Map.put(context, :write_error, message)
  end

  step "later requests to that app-server fail with the same error", context do
    assert {:error, %{"message" => message}} = Task.await(context.open_call, 5_000)
    assert message == context.write_error
    {pid, _} = World.codex_runtime(context, @thread)
    await_runtime(pid, &(&1.conn == nil))
    context
  end

  # --- an app-server that ignores a stop --------------------------------------------------

  # The fake ignores SIGTERM and a closed stdin when a "will-not-exit" file is in its
  # working directory: only a kill ends it.
  step "a Codex session whose app-server ignores being asked to stop", context do
    context = World.fake_providers(context)
    File.write!(Path.join(World.project(context, "shop").root, "will-not-exit"), "")
    context = World.launch_on(context, @thread, "codex", "hello")
    World.await_runs(context, @thread, ["completed"])
    {_, runtime} = World.codex_runtime(context, @thread)
    Map.merge(context, %{os_pid: Connection.os_pid(runtime.conn), killed_conn: runtime.conn})
  end

  step "the MC stops the session", context do
    gone = Process.monitor(context.killed_conn)
    started = System.monotonic_time(:millisecond)
    assert :ok = HalC2.Orchestration.release_session(World.thread_id(context, @thread))
    Map.merge(context, %{stopped_at: started, conn_gone: gone})
  end

  # The connection ends once its program has: so the program is gone by then.
  step "the app-server is killed two seconds later", context do
    ref = context.conn_gone

    receive do
      {:DOWN, ^ref, :process, _, _} -> :ok
    after
      10_000 -> flunk("the app-server was still waited on 10 seconds after the stop")
    end

    elapsed = System.monotonic_time(:millisecond) - context.stopped_at
    assert elapsed <= 2_500, "killed #{elapsed} ms after the stop"
    assert HalC2.Subprocess.Orphans.gone?(context.os_pid)
    context
  end

  # --- a settled thread's MCP servers ----------------------------------------------------

  step "a Codex thread has started stdio MCP servers", context do
    context = World.fake_providers(context)
    root = World.project(context, "shop").root
    File.write!(Path.join(root, "mcp-server"), "")
    context = World.launch_on(context, @thread, "codex", "hello")
    World.await_runs(context, @thread, ["completed"])
    mcp = root |> Path.join("mcp-server.pid") |> File.read!() |> String.to_integer()
    refute HalC2.Subprocess.Orphans.gone?(mcp)
    # The common "the thread is settled" settles it (`HalC2.Steps.Common`).
    Map.merge(context, %{mcp_server: mcp, settle_here: true, thread: @thread})
  end

  # The MCP server's stdin is the app-server's: it ends when the app-server does.
  step "those stdio MCP servers are stopped right away", context do
    await_os_exit(context.mcp_server, 200)
    context
  end

  # --- an app-server that never initializes ---------------------------------------------

  # The fake leaves initialize unanswered with a "hang-initialize" file in its working
  # directory. The 30 seconds are the MC's default wait; the scenario shortens it.
  step "the Codex app-server fails to initialise within 30 seconds", context do
    assert Application.get_env(:hal_c2, :codex_initialize_timeout_ms, 30_000) == 30_000
    World.put_app_env(:codex_initialize_timeout_ms, 300)
    context = World.fake_providers(context)
    hang = Path.join(World.project(context, "shop").root, "hang-initialize")
    File.write!(hang, "")
    context |> World.launch_on(@thread, "codex", "hello") |> Map.put(:hang_file, hang)
  end

  step "the waiting run fails", context do
    state = World.await_runs(context, @thread, ["failed"], 10_000)
    errors = state |> StreamState.list("provider-session") |> Enum.map(& &1["lastError"])

    assert "Codex could not start: the app-server did not answer within 300 ms." in errors,
           inspect(errors)

    context
  end

  step "the next run starts a fresh app-server with the current settings", context do
    File.rm!(context.hang_file)
    # 300 ms is shorter than the fake takes to start, so the healthy run gets the default.
    World.put_app_env(:codex_initialize_timeout_ms, 30_000)

    started =
      length(World.provider_log(context, "codex") |> Enum.filter(&Map.has_key?(&1, "argv")))

    context =
      context
      |> World.put_settings(%{
        "providers" => %{"codex" => %{"launchArgs" => "-c model_provider=fresh"}}
      })
      |> World.post_message(@thread, "hello")

    World.await_runs(context, @thread, ["failed", "completed"], 10_000)
    argvs = for %{"argv" => argv} <- World.provider_log(context, "codex"), do: argv
    assert length(argvs) == started + 1
    assert ["-c", "model_provider=fresh"] == Enum.take(List.last(argvs), -2)
    context
  end

  # --- a runtime that fails on Codex traffic ---------------------------------------------

  # A turn that runs until stopped, on an app-server the MC owns.
  defp waiting_turn(context) do
    context = context |> World.fake_providers() |> World.launch_on(@thread, "codex", "wait")
    World.await_runs(context, @thread, ["running"])
    {pid, runtime} = World.codex_runtime(context, @thread)
    Map.merge(context, %{runtime: pid, conn: runtime.conn})
  end

  step "a request to Codex is pending", context do
    context = waiting_turn(context)
    open = Task.async(fn -> Connection.call(context.conn, "test/hang", %{}, 30_000) end)
    World.await_provider_log(context, "codex", &(get_in(&1, ["in", "method"]) == "test/hang"))
    Map.put(context, :open_call, open)
  end

  # Params HAL-C2 cannot read make its handling of the notification raise.
  step "the Codex adapter crashes while reading, writing or handling a Codex message",
       context do
    World.codex_notify(context, @thread, "thread/started", %{"thread" => ["not", "an", "object"]})
  end

  step "the session closes with an error and the pending request fails", context do
    assert {:error, _} = Task.await(context.open_call, 5_000)
    state = World.await_runs(context, @thread, ["failed"])
    errors = state |> StreamState.list("provider-session") |> Enum.map(& &1["lastError"])

    assert "HAL-C2 failed to handle a Codex message (thread/started)." in errors,
           inspect(errors)

    refute Process.alive?(context.conn)
    context
  end

  step "Codex is waiting for an approval answer", context do
    context = waiting_turn(context)
    Map.put(context, :os_pid, Connection.os_pid(context.conn))
  end

  # As above, an approval request whose params HAL-C2 cannot read.
  step "the MC fails while handling that question", context do
    request = {:request, "approval-bad", "item/commandExecution/requestApproval", ["oops"]}
    send(context.runtime, {:json_rpc, context.conn, request})
    context
  end

  step "Codex receives an error and the session remains usable", context do
    answer =
      World.await_provider_log(
        context,
        "codex",
        &match?(%{"in" => %{"id" => "approval-bad", "error" => _}}, &1)
      )

    assert %{"code" => -32603, "message" => "HAL-C2 failed to handle " <> _} =
             answer["in"]["error"]

    # The turn runs on, and the next one is served by the same app-server.
    World.await_runs(context, @thread, ["running"])
    [run] = World.runs(context, @thread)

    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "run.interrupt",
        "threadId" => World.thread_id(context, @thread),
        "runId" => run["id"]
      })

    context = World.post_message(context, @thread, "hello")
    World.await_runs(context, @thread, ["interrupted", "completed"])
    {_, runtime} = World.codex_runtime(context, @thread)
    assert runtime.conn == context.conn
    assert Connection.os_pid(runtime.conn) == context.os_pid
    context
  end

  # --- a message too large to read -------------------------------------------------------

  step "Codex sends a message larger than 128 MiB", context do
    {_, runtime} = World.codex_runtime(context, @thread)
    conn = runtime.conn
    open = Task.async(fn -> Connection.call(conn, "test/hang", %{}, 60_000) end)
    World.await_provider_log(context, "codex", &(get_in(&1, ["in", "method"]) == "test/hang"))
    Connection.notify(conn, "test/huge", nil)
    Map.put(context, :open_call, open)
  end

  step "the turn fails saying Codex sent a message too large to read", context do
    state = World.await_runs(context, @thread, ["failed"], 30_000)
    errors = state |> StreamState.list("provider-session") |> Enum.map(& &1["lastError"])

    assert "Codex App Server sent a message too large to read (over 128 MiB)." in errors,
           inspect(errors)

    context
  end

  step "requests waiting on Codex fail too", context do
    assert {:error, %{"message" => message}} = Task.await(context.open_call, 5_000)
    assert message == "Codex App Server sent a message too large to read (over 128 MiB)."
    context
  end

  # --- an app-server that closes its output ----------------------------------------------

  step "Codex closes its output and keeps running", context do
    {_, runtime} = World.codex_runtime(context, @thread)
    # An app-server the MC owns directly: a durable one's output is a file, whose end
    # shows only once it exits (hal-c2#1379).
    assert :sys.get_state(runtime.conn).sub.durable == nil
    Connection.notify(runtime.conn, "test/mute", nil)
    Map.put(context, :muted_at, System.monotonic_time(:millisecond))
  end

  # Not waiting the second a program's stop is given, and not its exit code once
  # that stop killed it.
  step "within a quarter of a second the request fails saying Codex's input ended", context do
    assert Task.await(context.pending_call, 5_000) ==
             {:error, %{"message" => "Codex App Server input stream ended.", "ended" => true}}

    assert System.monotonic_time(:millisecond) - context.muted_at < 500
    context
  end

  step "an exit Codex reports within that time keeps its code", context do
    fake = Path.join(File.cwd!(), "test/support/fake_codex.py")

    {:ok, conn} =
      GenServer.start(Connection,
        cmd: ["python3", "-u", fake],
        handler: self(),
        program: "Codex App Server",
        eof_grace: 250
      )

    open = Task.async(fn -> Connection.call(conn, "test/hang", %{}, 30_000) end)
    Connection.notify(conn, "test/mute-exit", nil)

    assert {:error,
            %{
              "message" => "Codex App Server process exited with code 3",
              "exitCode" => 3,
              "ended" => true
            }} = Task.await(open, 5_000)

    context
  end

  # --- a Codex that exits before it starts -----------------------------------------------

  step "the Codex command exits with code 1 after printing {string}",
       %{args: [said]} = context do
    context = World.fake_providers(context)
    script = Path.join(context.fakes.dir, "dying-codex")
    File.write!(script, "#!/bin/sh\nprintf '%s\\n' #{inspect(said)} >&2\nexit 1\n")
    File.chmod!(script, 0o755)
    World.put_app_env(:codex_command, [script])
    Map.put(context, :codex_said, said)
  end

  step "the MC checks Codex or starts a turn with it", context do
    HalC2.Codex.Provider.load()
    {providers, context} = World.provider_list(context)

    context =
      context |> Map.put(:providers, providers) |> World.launch_on(@thread, "codex", "hello")

    World.await_runs(context, @thread, ["failed"])
    context
  end

  step "the provider status and the failed turn both end with {string}",
       %{args: [said]} = context do
    status = Enum.find(context.providers, &(&1["instanceId"] == "codex"))
    assert String.ends_with?(status["message"], said)
    state = World.stream(context, @thread)
    errors = state |> StreamState.list("provider-session") |> Enum.map(& &1["lastError"])
    assert Enum.any?(errors, &(is_binary(&1) and String.ends_with?(&1, said))), inspect(errors)
    context
  end

  # --- a launcher that fails before Codex starts -----------------------------------------

  @dns_error ~s(dial tcp: lookup llm-gateway.example: no such host)

  step ~s(the launcher Codex runs through prints a DNS error and then "Error: plugin exited with status 1"),
       context do
    context = World.fake_providers(context)
    script = Path.join(context.fakes.dir, "launcher-codex")
    said = ["Starting provider", @dns_error, "Error: plugin exited with status 1"]
    lines = Enum.map_join(said, "", &"printf '%s\\n' #{inspect(&1)} >&2\n")
    File.write!(script, "#!/bin/sh\n" <> lines <> "exit 1\n")
    File.chmod!(script, 0o755)
    World.put_app_env(:codex_command, [script])
    context
  end

  step "Codex fails to start", context do
    context = World.launch_on(context, @thread, "codex", "hello")
    World.await_runs(context, @thread, ["failed"])
    context
  end

  step "the thread's error shows the DNS error ahead of the generic one", context do
    state = World.stream(context, @thread)
    errors = state |> StreamState.list("provider-session") |> Enum.map(& &1["lastError"])
    error = Enum.find(errors, &(is_binary(&1) and &1 =~ @dns_error)) || flunk(inspect(errors))
    {dns, _} = :binary.match(error, @dns_error)
    {generic, _} = :binary.match(error, "Error: plugin exited with status 1")
    assert dns < generic, error
    context
  end

  # --- stops over waiting approvals ------------------------------------------------------

  # Upstream #23234: each stop over a waiting approval held one of Codex's 32 request
  # slots. Here the MC's own count of waiting requests is what refuses the 33rd.
  step "32 Codex turns on one Codex instance were stopped while an approval waited", context do
    context = World.fake_providers(context)

    Enum.reduce(1..32, context, fn i, context ->
      context =
        if i == 1,
          do: World.launch_on(context, @thread, "codex", "approve"),
          else: World.post_message(context, @thread, "approve")

      World.await_request(context, @thread)
      run = Enum.find(World.runs(context, @thread), &(&1["status"] == "running"))

      {:ok, _} =
        HalC2.Orchestration.dispatch(%{
          "type" => "run.interrupt",
          "threadId" => World.thread_id(context, @thread),
          "runId" => run["id"]
        })

      World.await_runs(context, @thread, List.duplicate("interrupted", i))
      context
    end)
  end

  step "a Codex turn in another thread asks for an approval", context do
    World.launch_on(context, "Other", "codex", "approve")
  end

  step "the approval is shown to the user", context do
    assert %{"status" => "pending"} = World.await_request(context, "Other")
    {_, runtime} = World.codex_runtime(context, @thread)
    assert runtime.requests == %{}
    requests = StreamState.list(World.stream(context, @thread), "runtime-request")
    # The fake asks each time for the same item, so the 32 are one request, cancelled.
    assert requests != [] and not Enum.any?(requests, &(&1["status"] == "pending"))
    context
  end

  # --- stopping a command of a thread Codex unloaded -------------------------------------

  step "Codex left a command running and the thread was settled", context do
    context =
      context
      |> World.fake_providers()
      |> World.launch_on(@thread, "codex", "run the dev server in the background")

    World.await_runs(context, @thread, ["completed"])
    id = World.thread_id(context, @thread)
    :ok = HalC2.Shell.subscribe(self())
    World.await_row(id, &(&1["runningBackgroundTasks"] != []))
    {{:ok, _}, context} = World.dispatch(context, %{"type" => "thread.settle", "threadId" => id})
    Map.put(context, :thread, @thread)
  end

  step "Codex has since unloaded the thread", context do
    cwd = World.thread(context, @thread)["worktreePath"] || World.project(context, "shop").root
    File.write!(Path.join(cwd, "thread-unloaded"), "")
    context
  end

  step "the command counts as already stopped", context do
    assert {:ok, _} = context.reply

    World.await_provider_log(
      context,
      "codex",
      &(get_in(&1, ["in", "method"]) == "thread/backgroundTerminals/terminate")
    )

    item =
      World.await_value(context, @thread, fn state ->
        Enum.find(
          StreamState.list(state, "turn-item"),
          &(&1["nativeItemRef"]["nativeId"] == "cmd-bg" and &1["status"] != "running")
        )
      end)

    assert item["status"] == "interrupted"
    context
  end

  step "the running banner clears", context do
    World.await_row(World.thread_id(context, @thread), &(&1["runningBackgroundTasks"] == []))
    context
  end

  # --- a subagent's late turn ------------------------------------------------------------

  # Upstream #25322. In the MC a thread's subagents run in its app-server and each
  # thread has its own; the runtime taking that app-server's reports is what must not
  # wait on Codex's answer to the late turn's stop.
  step "a Codex run was stopped while one of its subagents was still working", context do
    context = context |> World.fake_providers() |> World.launch_on(@thread, "codex", "wait")
    World.await_running(context, @thread)
    World.await_provider_log(context, "codex", &(get_in(&1, ["in", "method"]) == "turn/start"))
    {_, runtime} = World.codex_runtime(context, @thread)
    ctx = %{"threadId" => runtime.native_thread_id, "turnId" => runtime.turn.native_turn_id}

    World.codex_notify(
      context,
      @thread,
      "item/started",
      Map.put(ctx, "item", %{
        "type" => "collabAgentToolCall",
        "id" => "collab-1",
        "tool" => "spawnAgent",
        "prompt" => "List the modules in lib",
        "senderThreadId" => runtime.native_thread_id,
        "receiverThreadIds" => ["native-child-1"],
        "status" => "inProgress",
        "agentsStates" => %{}
      })
    )

    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "run.interrupt",
        "threadId" => World.thread_id(context, @thread),
        "runId" => World.latest_run(context, @thread)["id"]
      })

    World.await_runs(context, @thread, ["interrupted"])
    context
  end

  step "Codex does not answer a stop", context do
    # From here on, Codex never answers a stop (the fake reads the switch in its cwd).
    cwd = World.thread(context, @thread)["worktreePath"] || World.project(context, "shop").root
    File.write!(Path.join(cwd, "interrupt-unanswered"), "")
    context
  end

  step "the subagent starts another turn and HAL-C2 stops it", context do
    World.codex_notify(context, @thread, "turn/started", %{
      "threadId" => "native-child-1",
      "turn" => %{"id" => "native-child-turn-9", "status" => "inProgress"}
    })

    World.await_provider_log(context, "codex", fn entry ->
      get_in(entry, ["in", "method"]) == "turn/interrupt" and
        get_in(entry, ["in", "params", "turnId"]) == "native-child-turn-9"
    end)

    context
  end

  # Waiting on the unanswered stop would hold the runtime for the call's 30 seconds.
  step "the thread's next message runs without waiting on Codex's answer to that stop", context do
    context = World.post_message(context, @thread, "hello")
    World.await_runs(context, @thread, ["interrupted", "completed"], 5_000)
    assert [_ | _] = World.replies(context, @thread)
    context
  end

  # --- a conversation another Codex client holds -----------------------------------------

  # The thread's next message resumes its conversation in a new app-server, which Codex
  # refuses as it does while another client sharing the Codex home has it loaded.
  step "the Codex app has the thread's Codex conversation open on the same Codex home",
       context do
    context = context |> World.fake_providers() |> World.launch_on(@thread, "codex", "hello")
    World.await_runs(context, @thread, ["completed"])
    {pid, runtime} = World.codex_runtime(context, @thread)
    kill_and_await(pid, runtime.conn)
    native = runtime.native_thread_id
    World.put_os_env("FAKE_CODEX_RESUME_ERROR", "thread #{native} already has an active writer")
    context
  end

  step "the turn fails telling the user to quit the other Codex client and try again",
       context do
    state = World.await_runs(context, @thread, ["completed", "failed"])
    assert [%{"lastError" => error}] = StreamState.list(state, "provider-session")
    assert error =~ "open in another Codex client"
    assert error =~ "Quit that client, then send your message again."
    context
  end

  # --- helpers ---------------------------------------------------------------------------

  # Kills the app-server by the pid its connection started (never found by name), and
  # returns once the thread's runtime has taken in its connection's end.
  # An OS process is no BEAM process to monitor: looked at every 10 ms, `tries` times.
  defp await_os_exit(os_pid, tries) do
    cond do
      HalC2.Subprocess.Orphans.gone?(os_pid) -> :ok
      tries == 0 -> flunk("process #{os_pid} is still running")
      true -> await_os_exit_after(os_pid, tries)
    end
  end

  defp await_os_exit_after(os_pid, tries) do
    Process.sleep(10)
    await_os_exit(os_pid, tries - 1)
  end

  defp kill_and_await(runtime, conn) do
    ref = Process.monitor(conn)
    os_pid = HalC2.Subprocess.os_pid(:sys.get_state(conn).sub)
    {_, 0} = System.cmd("kill", ["-9", Integer.to_string(os_pid)])
    assert_receive {:DOWN, ^ref, :process, _, _}, 5_000
    await_runtime(runtime, &(&1.conn == nil))
  end

  # Each check is a round trip through the runtime's mailbox, behind what reached it first.
  defp await_runtime(runtime, fun, tries \\ 1_000) do
    cond do
      fun.(:sys.get_state(runtime)) -> :ok
      tries == 0 -> flunk("the Codex runtime never got there")
      true -> await_runtime(runtime, fun, tries - 1)
    end
  end
end
