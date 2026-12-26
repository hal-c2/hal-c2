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

  # --- a message too large to read --------------------------------------------------------

  # Real bytes, so the limit is the one the MC ships with. One of just that size is read
  # first: the call after it is answered.
  step "Codex sends a message larger than 128 MiB", context do
    {_, runtime} = World.codex_runtime(context, @thread)
    conn = runtime.conn
    mib = 1024 * 1024
    :ok = Connection.notify(conn, "test/large", %{"bytes" => 128 * mib})
    assert {:ok, _} = Connection.call(conn, "account/read", %{}, 60_000)

    open =
      for n <- 1..2 do
        asked = %{"method" => "test/hang", "params" => %{"n" => n}}
        call = Task.async(fn -> Connection.call(conn, "test/hang", %{"n" => n}, 60_000) end)

        World.await_provider_log(
          context,
          "codex",
          &(Map.take(&1["in"] || %{}, Map.keys(asked)) == asked)
        )

        call
      end

    :ok = Connection.notify(conn, "test/large", %{"bytes" => 128 * mib + 1})
    Map.merge(context, %{open_calls: open, killed_conn: conn})
  end

  step "the turn fails saying Codex sent a message too large to read", context do
    state = World.await_runs(context, @thread, ["failed"], 60_000)
    said = "Codex sent a message too large to read."
    assert [%{"lastError" => ^said}] = StreamState.list(state, "provider-session")
    context
  end

  step "requests waiting on Codex fail too", context do
    for call <- context.open_calls do
      assert {:error, %{"message" => "Codex App Server sent a message too large to read"}} =
               Task.await(call, 5_000)
    end

    refute Process.alive?(context.killed_conn)

    # Only the session ended: the thread's next message has an app-server of its own.
    context = World.post_message(context, @thread, "hello")
    World.await_runs(context, @thread, ["failed", "completed"])
    context
  end

  # --- a turn's plan once it ends ---------------------------------------------------------

  step "a Codex turn emits a plan update", context do
    context =
      context |> World.fake_providers() |> World.launch_on(@thread, "codex", "wait for me")

    World.await_running(context, @thread)
    plan_update(context)
  end

  step "the plan update is recorded and the turn finishes", context do
    assert {"active", ["completed", "running", "pending"]} = plan_of(context)
    context = World.complete_codex_turn(context, @thread)
    World.await_runs(context, @thread, ["completed"])
    context
  end

  step "the plan item is marked completed rather than remaining stuck in running state",
       context do
    # What Codex never started is not claimed as done.
    assert {"completed", ["completed", "completed", "pending"]} = plan_of(context)

    # Nor is anything of a turn that did not complete.
    for {how, runs} <- [
          {"interrupted", ~w(completed interrupted)},
          {"failed", ~w(completed interrupted failed)}
        ] do
      World.post_message(context, @thread, "wait for me")
      World.await_running(context, @thread)
      plan_update(context)
      {_, runtime} = World.codex_runtime(context, @thread)
      turn = %{"id" => runtime.turn.native_turn_id, "status" => how}
      World.codex_notify(context, @thread, "turn/completed", %{"turn" => turn})
      World.await_runs(context, @thread, runs)
      assert {"active", ["completed", "pending", "pending"]} = plan_of(context)
    end

    context
  end

  defp plan_update(context) do
    {pid, runtime} = World.codex_runtime(context, @thread)

    steps =
      for {step, status} <- [{"Read", "completed"}, {"Fix", "inProgress"}, {"Test", "pending"}],
          do: %{"step" => step, "status" => status}

    World.codex_notify(context, @thread, "turn/plan/updated", %{
      "threadId" => runtime.native_thread_id,
      "turnId" => runtime.turn.native_turn_id,
      "plan" => steps
    })

    :ok = GenServer.call(pid, :settle)
    context
  end

  # The last run's plan and its steps' statuses, which the thread's own item agrees with.
  defp plan_of(context) do
    state = World.state(context, @thread)
    run = state |> StreamState.list("run") |> Enum.max_by(& &1["ordinal"])
    [plan] = state |> StreamState.list("plan") |> Enum.filter(&(&1["runId"] == run["id"]))
    [item] = Enum.filter(StreamState.list(state, "turn-item"), &(&1["planId"] == plan["id"]))
    assert item["type"] == "todo_list" and item["steps"] == plan["steps"]
    {plan["status"], Enum.map(plan["steps"], & &1["status"])}
  end

  # --- a connection Codex could not make or keep ------------------------------------------

  @connection_errors [
    %{"httpConnectionFailed" => %{"httpStatusCode" => nil}},
    %{"responseStreamConnectionFailed" => %{}},
    "responseStreamDisconnected"
  ]

  step "a Codex turn fails with a structured connection error carrying no HTTP status",
       context do
    context |> World.fake_providers() |> Map.put(:connection_errors, @connection_errors)
  end

  step "the turn ends with that error", context do
    Enum.reduce(context.connection_errors, context, fn info, context ->
      error = %{"message" => "error sending request", "codexErrorInfo" => info}
      # Codex may report it on its own before the turn's end, or only with it.
      Enum.reduce([true, false], context, &end_with(&2, "#{inspect(info)} #{&1}", error, &1))
    end)
  end

  step "the MC classifies the terminal failure as a transport error while preserving usage-limit precedence for 429 errors",
       context do
    for info <- context.connection_errors, reported <- [true, false] do
      assert %{"class" => "transport_error", "message" => "error sending request"} =
               failure_in(context, "#{inspect(info)} #{reported}")
    end

    for reported <- [true, false] do
      error = %{
        "message" => "exceeded retry limit, last status: 429 Too Many Requests",
        "codexErrorInfo" => %{"httpConnectionFailed" => %{"httpStatusCode" => 429}}
      }

      title = "limited #{reported}"
      context = end_with(context, title, error, reported)
      assert %{"class" => "usage_limit"} = failure_in(context, title)
    end

    context
  end

  defp end_with(context, title, error, reported) do
    context = World.launch_on(context, title, "codex", "wait for me")
    World.await_running(context, title)
    {_, runtime} = World.codex_runtime(context, title)
    ids = %{"threadId" => runtime.native_thread_id, "turnId" => runtime.turn.native_turn_id}
    given_up = Map.merge(ids, %{"willRetry" => false, "error" => error})
    if reported, do: World.codex_notify(context, title, "error", given_up)

    World.codex_notify(context, title, "turn/completed", %{
      "turn" => %{"id" => ids["turnId"], "status" => "failed", "error" => error}
    })

    World.await_runs(context, title, ["failed"])
    context
  end

  defp failure_in(context, title) do
    context
    |> World.state(title)
    |> StreamState.list("turn-item")
    |> Enum.find_value(&(&1["type"] == "error" and &1["failure"]))
  end

  # --- an app-server that stops taking input ---------------------------------------------

  step "the Codex app-server stops accepting input but keeps its output open", context do
    {_, runtime} = World.codex_runtime(context, @thread)
    conn = runtime.conn
    open = Task.async(fn -> Connection.call(conn, "test/hang", %{}, 30_000) end)
    World.await_provider_log(context, "codex", &(get_in(&1, ["in", "method"]) == "test/hang"))
    {:ok, _} = Connection.call(conn, "test/deaf", %{})
    # The next thing written to it, as a steer or an answer would be.
    later = Task.async(fn -> Connection.call(conn, "test/hang", %{}, 30_000) end)

    # The same for an app-server the MC keeps across its restart. Asked rather than
    # called, so the hang is written before the deaf.
    durable = durable_codex()
    :ok = Connection.ask(durable, "test/hang", %{}, :open)
    {:ok, _} = Connection.call(durable, "test/deaf", %{})
    :ok = Connection.ask(durable, "test/hang", %{}, :later)

    Map.merge(context, %{open_call: open, later_call: later, killed_conn: conn, durable: durable})
  end

  step "the turn fails with the write error instead of waiting", context do
    assert {:error, %{"message" => message}} = Task.await(context.later_call, 5_000)
    assert message =~ "stopped taking input"
    state = World.await_runs(context, @thread, ["failed"])
    assert Enum.any?(StreamState.list(state, "provider-session"), &(&1["lastError"] == message))
    durable = context.durable
    assert_receive {:json_rpc, ^durable, {:reply, :later, {:error, %{"message" => said}}}}, 5_000
    assert said == message
    Map.put(context, :write_error, message)
  end

  step "later requests to that app-server fail with the same error", context do
    assert {:error, %{"message" => message}} = Task.await(context.open_call, 5_000)
    assert message == context.write_error
    durable = context.durable

    assert_receive {:json_rpc, ^durable, {:reply, :open, {:error, %{"message" => ^message}}}},
                   5_000

    {pid, _} = World.codex_runtime(context, @thread)
    await_runtime(pid, &(&1.conn == nil))
    context
  end

  # --- an app-server the MC keeps that dies at a write (hal-c2#3367) ---------------------

  # With its stderr kept, as a thread's runtime keeps an adopted app-server's.
  step "a Codex app-server the MC keeps is answering a request", context do
    durable = durable_codex(stderr_tail: true)
    :ok = Connection.ask(durable, "test/hang", %{}, :open)
    Map.put(context, :durable, durable)
  end

  step "it closes its input, prints {string} and exits with code {int}",
       %{args: [said, code]} = context do
    {:ok, _} = Connection.call(context.durable, "test/die", %{"said" => said, "code" => code})
    context
  end

  step "the MC writes it another request", context do
    :ok = Connection.ask(context.durable, "test/hang", %{}, :later)
    context
  end

  step "both requests fail saying {string}", %{args: [message]} = context do
    durable = context.durable

    errors =
      for label <- [:open, :later] do
        assert_receive {:json_rpc, ^durable, {:reply, ^label, {:error, error}}}, 5_000
        assert error["message"] == message
        error
      end

    Map.put(context, :errors, errors)
  end

  step "the failures carry {string}", %{args: [said]} = context do
    for error <- context.errors, do: assert(error["stderr"] == said)
    context
  end

  # --- an app-server that closes its output ----------------------------------------------

  step "Codex closes its output and keeps running", context do
    durable = durable_codex()
    :ok = Connection.ask(durable, "test/hang", %{}, :pending)
    {_, runtime} = World.codex_runtime(context, @thread)
    Connection.notify(runtime.conn, "test/mute", nil)
    muted_at = System.monotonic_time(:millisecond)
    Connection.notify(durable, "test/mute", nil)

    Map.merge(context, %{
      muted_at: muted_at,
      durable: durable,
      durable_muted_at: System.monotonic_time(:millisecond)
    })
  end

  # Not waiting the second a program's stop is given, and not its exit code once
  # that stop killed it.
  step "within a quarter of a second the request fails saying Codex's input ended", context do
    assert Task.await(context.pending_call, 5_000) ==
             {:error, %{"message" => "Codex App Server input stream ended.", "ended" => true}}

    assert System.monotonic_time(:millisecond) - context.muted_at < 500

    durable = context.durable
    ended = %{"message" => "Codex App Server input stream ended.", "ended" => true}
    assert_receive {:json_rpc, ^durable, {:reply, :pending, {:error, ^ended}}}, 5_000
    assert System.monotonic_time(:millisecond) - context.durable_muted_at < 500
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

    exited = %{
      "message" => "Codex App Server process exited with code 3",
      "exitCode" => 3,
      "ended" => true
    }

    assert Task.await(open, 5_000) == {:error, exited}

    durable = durable_codex()
    :ok = Connection.ask(durable, "test/hang", %{}, :exiting)
    Connection.notify(durable, "test/mute-exit", nil)
    assert_receive {:json_rpc, ^durable, {:reply, :exiting, {:error, ^exited}}}, 5_000
    context
  end

  # An app-server as the MC keeps it across its own restart (the default off Windows),
  # started on its own, since the test MC starts the thread's owned. Only its start is
  # durable: what the scenario starts after it is as the test MC starts it.
  defp durable_codex(opts \\ []) do
    fake = Path.join(File.cwd!(), "test/support/fake_codex.py")
    previous = Application.fetch_env(:hal_c2, :durable_programs)
    Application.put_env(:hal_c2, :durable_programs, true)

    {:ok, conn} =
      try do
        GenServer.start(
          Connection,
          [
            cmd: ["python3", "-u", fake],
            handler: self(),
            program: "Codex App Server",
            eof_grace: 250,
            durable: "durable Codex"
          ] ++ opts
        )
      after
        case previous do
          {:ok, value} -> Application.put_env(:hal_c2, :durable_programs, value)
          :error -> Application.delete_env(:hal_c2, :durable_programs)
        end
      end

    assert %{durable: %{dir: _}} = :sys.get_state(conn).sub

    ExUnit.Callbacks.on_exit(fn ->
      try do
        GenServer.stop(conn)
      catch
        :exit, _ -> :ok
      end
    end)

    conn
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

  # Not settled: settling stops the session, ending the command (thread-organization.feature).
  step "Codex left a command running after its turn", context do
    context =
      context
      |> World.fake_providers()
      |> World.launch_on(@thread, "codex", "run the dev server in the background")

    World.await_runs(context, @thread, ["completed"])
    id = World.thread_id(context, @thread)
    :ok = HalC2.Shell.subscribe(self())
    World.await_row(id, &(&1["runningBackgroundTasks"] != []))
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

  # --- turns Codex ends as overloaded (upstream #25611) -------------------------------------
  #
  # The MC's wait before each retry is set far off (`:codex_overload_retry_ms`): a scenario
  # lets a retry go itself (`release_overload_retry/1`), once it has seen the wait.

  step "Codex ends the turn because its servers are overloaded", context do
    World.put_app_env(:codex_overload_retry_ms, 3_600_000)
    context = end_overloaded(context)
    run = World.latest_run(context, @thread)
    Map.put(context, :overload_wait, %{run: run, item: await_retry(context, 1)})
  end

  step "the MC retries the turn in the same Codex conversation without resending the message",
       context do
    [first] = turn_starts(context)
    release_overload_retry(context)

    retry =
      World.await_provider_log(context, "codex", fn entry ->
        get_in(entry, ["in", "method"]) == "turn/start" and
          get_in(entry, ["in", "params", "input"]) == []
      end)

    assert get_in(retry, ["in", "params", "threadId"]) ==
             get_in(first, ["in", "params", "threadId"])

    # The retried turn is the run's next provider turn; the message went to Codex once.
    {pid, _} = World.codex_runtime(context, @thread)

    await_runtime(
      pid,
      &match?(%{turn: %{native_turn_id: id}, overload: %{hold: nil}} when id != nil, &1)
    )

    assert [_, _] = turn_starts(context)

    state = World.await_runs(context, @thread, ["running"])
    turns = StreamState.list(state, "provider-turn")
    assert Enum.sort(Enum.map(turns, & &1["status"])) == ["failed", "running"]
    context
  end

  step "the run stays active while it waits", context do
    %{run: run, item: item} = context.overload_wait
    assert run["status"] == "running"
    assert item["status"] == "running"
    assert item["retry"] == %{"attempt" => 1, "maxAttempts" => 5, "retryDelayMs" => 2_000}
    assert %{"status" => "running"} = World.latest_run(context, @thread)
    context
  end

  step "every Codex retry ends because its servers are overloaded", context do
    World.put_app_env(:codex_overload_retry_ms, 3_600_000)

    context
    |> World.fake_providers()
    |> World.launch_on(@thread, "codex", "overloaded")
    |> Map.put(:thread, @thread)
  end

  step "the MC waits between 2 and 30 seconds before each retry", context do
    delays =
      for attempt <- 1..5 do
        item = await_retry(context, attempt)
        release_overload_retry(context)
        item["retry"]["retryDelayMs"]
      end

    assert delays == [2_000, 4_000, 8_000, 16_000, 30_000]
    context
  end

  step "after five retries the run fails", context do
    state = World.await_runs(context, @thread, ["failed"])
    turns = StreamState.list(state, "provider-turn")
    assert length(turns) == 6 and Enum.all?(turns, &(&1["status"] == "failed"))

    assert [retry] =
             for(item <- StreamState.list(state, "turn-item"), item["retry"], do: item)

    assert retry["status"] == "failed"
    assert retry["retry"]["attempt"] == 5
    assert length(turn_starts(context)) == 6
    context
  end

  # --- a turn that fails for good with steers Codex never read (hal-c2#3437) -------------

  step "Codex ends the turn with an error", context do
    fail_turn(context, %{"message" => "Something went wrong."})
    World.await_runs(context, @thread, ["failed"])
    context
  end

  # The first turn and four retries end overloaded; the fifth retry runs.
  step "a Codex turn is running its fifth retry after Codex was overloaded", context do
    World.put_app_env(:codex_overload_retry_ms, 3_600_000)

    context =
      context |> World.fake_providers() |> World.launch_on(@thread, "codex", "wait for me")

    World.await_running(context, @thread)
    World.await_provider_log(context, "codex", &(get_in(&1, ["in", "method"]) == "turn/start"))
    {pid, _} = World.codex_runtime(context, @thread)

    for attempt <- 1..5 do
      end_overloaded(context)
      await_retry(context, attempt)
      release_overload_retry(context)

      await_runtime(
        pid,
        &match?(%{turn: %{native_turn_id: id}, overload: %{hold: nil}} when id != nil, &1)
      )
    end

    assert length(turn_starts(context)) == 6
    context
  end

  step "Codex ends the retried turn as overloaded once more", context do
    fail_turn(context, %{
      "message" => "Selected model is at capacity. Please try a different model.",
      "codexErrorInfo" => "serverOverloaded"
    })

    World.await_runs(context, @thread, ["failed"])
    context
  end

  step "a Codex turn is waiting to retry after Codex was overloaded", context do
    World.put_app_env(:codex_overload_retry_ms, 3_600_000)

    context =
      context
      |> World.fake_providers()
      |> World.launch_on(@thread, "codex", "wait for me")
      |> Map.put(:thread, @thread)

    World.await_running(context, @thread)
    World.await_provider_log(context, "codex", &(get_in(&1, ["in", "method"]) == "turn/start"))
    context = end_overloaded(context)
    await_retry(context, 1)
    {_, %{overload: %{hold: hold}}} = World.codex_runtime(context, @thread)
    Map.put(context, :overload_hold, hold)
  end

  step "the user steers \"also check docs\"", context do
    {{:ok, _}, context} =
      World.send_message(context, @thread, "also check docs", %{
        "deliveryIntent" => "steer",
        "dispatchMode" => %{"type" => "steer_active"}
      })

    context
  end

  # The wait the Stop ended runs out after it: still no retry.
  step "no retry is started and the run ends", context do
    World.await_runs(context, @thread, ["interrupted"])
    {pid, _} = World.codex_runtime(context, @thread)
    send(pid, {:overload_retry, context.overload_hold})
    await_runtime(pid, &(&1.turn == nil))
    assert [_] = turn_starts(context)
    assert %{"status" => "interrupted"} = World.latest_run(context, @thread)
    context
  end

  step "the retried turn receives {string}", %{args: [text]} = context do
    release_overload_retry(context)

    retry =
      World.await_provider_log(context, "codex", fn entry ->
        get_in(entry, ["in", "method"]) == "turn/start" and
          get_in(entry, ["in", "params", "input"]) != [] and
          not (get_in(entry, ["in", "params", "input"])
               |> inspect()
               |> String.contains?("wait for me"))
      end)

    assert get_in(retry, ["in", "params", "input"]) == [%{"type" => "text", "text" => text}]
    assert [_, _] = turn_starts(context)
    World.await_runs(context, @thread, ["completed"])
    context
  end

  # --- helpers ---------------------------------------------------------------------------

  # Codex ending the running turn failed as overloaded, as the app-server would; returns
  # once the runtime holds the run for the retry.
  defp end_overloaded(context) do
    {pid, _} = World.codex_runtime(context, @thread)

    fail_turn(context, %{
      "message" => "Selected model is at capacity. Please try a different model.",
      "codexErrorInfo" => "serverOverloaded"
    })

    await_runtime(pid, &match?(%{overload: %{hold: hold}} when hold != nil, &1))
    context
  end

  # Codex ends the running turn failed with `error`.
  defp fail_turn(context, error) do
    {_, runtime} = World.codex_runtime(context, @thread)

    World.codex_notify(context, @thread, "turn/completed", %{
      "threadId" => runtime.native_thread_id,
      "turn" => %{"id" => runtime.turn.native_turn_id, "status" => "failed", "error" => error}
    })
  end

  # The run's retry entry once it waits before retry `attempt`.
  defp await_retry(context, attempt) do
    World.await_value(context, @thread, fn state ->
      Enum.find(
        StreamState.list(state, "turn-item"),
        &(&1["status"] == "running" and get_in(&1, ["retry", "attempt"]) == attempt)
      )
    end)
  end

  # Ends the MC's wait before the next retry now, as its timer would.
  defp release_overload_retry(context) do
    {pid, %{overload: %{hold: hold}}} = World.codex_runtime(context, @thread)
    assert hold != nil
    send(pid, {:overload_retry, hold})
  end

  defp turn_starts(context) do
    context
    |> World.provider_log("codex")
    |> Enum.filter(&(get_in(&1, ["in", "method"]) == "turn/start"))
  end

  # Kills the app-server by the pid its connection started (never found by name), and
  # returns once the thread's runtime has taken in its connection's end.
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
