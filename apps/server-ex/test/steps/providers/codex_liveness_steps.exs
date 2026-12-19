defmodule HalC2.Steps.Providers.CodexLiveness do
  @moduledoc """
  Steps for `features/providers/codex.feature`: a Codex session never hangs silently
  (upstream #26555, #31192). An app-server that does not start, an adapter that crashes
  and a request the MC fails to handle each end in an error, on `fake_codex.py` as
  `HalC2.Steps.Providers.Codex` runs.
  """
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.JsonRpc.Connection
  alias HalC2.Test.Mc.World

  @thread "Codex work"

  # --- an app-server that does not start (upstream #26555) ---------------------------------

  # The instance's own variables hang the fake's `initialize`, so the settings the next
  # run reads, without them, are what start an app-server that answers.
  step "the Codex app-server fails to initialise within 30 seconds", context do
    context = World.fake_providers(context)
    World.put_app_env(:codex_initialize_timeout_ms, 2_000)
    instance_env([%{"name" => "FAKE_CODEX_PROBE_HANG", "value" => "1"}])

    # The launch waits on the turn's start, so the app-server the runtime starts is
    # seen as it is spawned: what the runtimes' supervisor spawns is traced, and what
    # they spawn in turn.
    supervisor = GenServer.whereis(HalC2.Plugins.sessions("codex"))
    :erlang.trace(supervisor, true, [:procs, :set_on_spawn])
    launch = Task.async(fn -> World.launch_on(context, @thread, "codex", "hello") end)
    {runtime, conn} = await_connection()
    os_pid = await_os_pid(conn)
    :erlang.trace(supervisor, false, [:procs, :set_on_spawn])
    context = Task.await(launch, 30_000)

    Map.put(context, :hung, %{runtime: runtime, conn: Process.monitor(conn), os_pid: os_pid})
  end

  step "the waiting run fails", context do
    World.await_runs(context, @thread, ["failed"])
    assert World.latest_run(context, @thread)["failure"] =~ "did not answer within"

    # Its app-server is stopped, not left running unowned.
    ref = context.hung.conn
    assert_receive {:DOWN, ^ref, :process, _, _}, 5_000
    assert gone?(context.hung.os_pid)
    context
  end

  step "the next run starts a fresh app-server with the current settings", context do
    instance_env([])
    context = World.post_message(context, @thread, "hello again")
    World.await_runs(context, @thread, ["failed", "completed"])

    {runtime, state} = World.codex_runtime(context, @thread)
    assert runtime == context.hung.runtime
    assert HalC2.Subprocess.os_pid(:sys.get_state(state.conn).sub) != context.hung.os_pid
    context
  end

  # --- an adapter that crashes (upstream #31192) ---------------------------------------------

  # One running turn per way the adapter can crash, each with a call to its Codex that
  # Codex never answers (the fake leaves `model/list` unanswered).
  step "a request to Codex is pending", context do
    context = World.fake_providers(context)
    # What fails the run of a runtime that crashed.
    HalC2.Test.Mc.ensure(HalC2.Orchestration.TurnWatch)
    World.put_os_env("FAKE_CODEX_MODELS_HANG", "1")

    [:reading, :writing, :handling]
    |> Enum.with_index(1)
    |> Enum.reduce(Map.put(context, :sessions, %{}), fn {kind, n}, context ->
      title = "Codex #{kind}"
      context = World.launch_on(context, title, "codex", "wait for me")
      World.await_running(context, title)
      {runtime, state} = World.codex_runtime(context, title)
      conn = state.conn
      pending = Task.async(fn -> Connection.call(conn, "model/list", %{}, 60_000) end)
      World.await_provider_log(context, "codex", fn _ -> pending_calls(context) >= n end)
      session = %{title: title, runtime: runtime, conn: conn, pending: pending}
      put_in(context.sessions[kind], session)
    end)
  end

  step "the Codex adapter crashes while reading, writing or handling a Codex message",
       context do
    %{reading: reading, writing: writing, handling: handling} = context.sessions

    # Its reader, which takes what Codex writes, dies.
    Process.exit(:sys.get_state(reading.conn).sub.reader, :kill)

    # Writing a message raises in the connection (it cannot be encoded).
    {pid, ref} =
      spawn_monitor(fn -> Connection.call(writing.conn, "model/list", %{"bad" => {:term}}) end)

    assert_receive {:DOWN, ^ref, :process, ^pid, _}, 5_000

    # The runtime handling Codex's messages dies.
    Process.exit(handling.runtime, :kill)
    context
  end

  step "the session closes with an error and the pending request fails", context do
    for {_kind, session} <- context.sessions do
      assert {:error, _} = Task.await(session.pending, 5_000)
      World.await_runs(context, session.title, ["failed"])
      assert is_binary(World.latest_run(context, session.title)["failure"])
      refute Process.alive?(session.conn)
    end

    context
  end

  # --- a request the MC fails to handle (upstream #31192) -------------------------------------

  step "Codex is waiting for an approval answer", context do
    context =
      context |> World.fake_providers() |> World.launch_on(@thread, "codex", "wait for me")

    World.await_running(context, @thread)
    World.await_provider_log(context, "codex", &(get_in(&1, ["in", "method"]) == "turn/start"))
    {runtime, state} = World.codex_runtime(context, @thread)
    Map.put(context, :session, %{runtime: runtime, conn: state.conn})
  end

  # Params the approval's handling cannot read: it raises. Codex's answer is awaited
  # here, so the log of the failure is captured with it.
  step "the MC fails while handling that question", context do
    log =
      ExUnit.CaptureLog.capture_log(fn ->
        send(
          context.session.runtime,
          {:json_rpc, context.session.conn,
           {:request, "approval-broken", "item/commandExecution/requestApproval",
            ["not", "a", "map"]}}
        )

        World.await_provider_log(
          context,
          "codex",
          &(get_in(&1, ["in", "id"]) == "approval-broken")
        )
      end)

    Map.put(context, :failure_log, log)
  end

  step "Codex receives an error and the session remains usable", context do
    World.await_provider_log(
      context,
      "codex",
      &(get_in(&1, ["in", "id"]) == "approval-broken" and
          get_in(&1, ["in", "error", "code"]) == -32603)
    )

    # The log names the exception and where it was raised, not the request's params.
    log = context.failure_log
    assert log =~ "item/commandExecution/requestApproval", log
    assert log =~ "ArgumentError", log
    assert log =~ "thread_runtime.ex", log
    refute log =~ "\"not\"", log

    # The same runtime goes on, on the same app-server, and opens the next approval.
    {runtime, state} = World.codex_runtime(context, @thread)
    assert runtime == context.session.runtime
    assert state.conn == context.session.conn

    send(
      runtime,
      {:json_rpc, state.conn,
       {:request, "approval-next", "item/commandExecution/requestApproval",
        %{"itemId" => "cmd-next", "command" => "ls", "threadId" => "t", "turnId" => "u"}}}
    )

    {_, state} = World.codex_runtime(context, @thread)
    assert map_size(state.requests) == 1
    World.await_runs(context, @thread, ["running"])
    context
  end

  # --- helpers ---------------------------------------------------------------------------------

  defp instance_env(variables) do
    World.merge_settings(%{
      "providerInstances" => %{
        "codex" => %{"driver" => "codex", "enabled" => true, "environment" => variables}
      }
    })
  end

  # The first JSON-RPC connection a traced process spawns, and that process.
  defp await_connection do
    receive do
      {:trace, parent, :spawn, pid, {:proc_lib, :init_p, [_, _, :gen, :init_it, args]}} ->
        if HalC2.JsonRpc.Connection in args, do: {parent, pid}, else: await_connection()
    after
      5_000 -> flunk("no Codex app-server was started")
    end
  end

  # Its program's pid, once it runs: the state is read as soon as its start is done.
  defp await_os_pid(conn), do: HalC2.Subprocess.os_pid(:sys.get_state(conn).sub)

  defp pending_calls(context) do
    context
    |> World.provider_log("codex")
    |> Enum.count(&(get_in(&1, ["in", "method"]) == "model/list"))
  end

  # A process that no longer runs: none with its pid, or one only waiting to be reaped.
  defp gone?(os_pid) do
    case File.read("/proc/#{os_pid}/stat") do
      {:ok, stat} -> stat |> String.split(") ") |> List.last() |> String.starts_with?("Z")
      {:error, _} -> true
    end
  end
end
