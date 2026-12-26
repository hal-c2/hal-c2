defmodule HalC2.CodexLivenessPropTest do
  @moduledoc """
  A state machine over the runs of one Codex thread (`HalC2.Codex.ThreadRuntime`)
  where its app-server and its runtime fail in the ways upstream #26555 and #31192
  name: an app-server that never answers `initialize`, a connection whose reader dies
  or whose write raises, a runtime killed mid-turn, a request Codex sends that the MC
  fails to handle, an app-server that exits between turns, which the runtime has not
  heard of when the next turn comes, and one that exits after the runtime looked at it for
  the turn and before it could be sent the turn (hal-c2#4054).

  The promise: a run they hit ends (failed, or interrupted when the user stops it)
  rather than hanging; the run after any of them completes on a working app-server;
  the run that meets an exit it has not heard of completes on a new app-server, which is
  sent its message once;
  a request the MC failed to handle is answered as an error on a session that goes
  on; and no app-server the thread started is left running beside the one its
  runtime holds.

  The turns run on the fake app-server in `test/support/fake_codex.py`: a turn saying
  "wait" stays open until stopped, any other is answered at once.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.{Orchestration, StreamState}
  alias HalC2.JsonRpc.Connection
  alias HalC2.Test.GoneAtSend

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  @tid "codex-thread"
  @fake_codex Path.expand("../../test/support/fake_codex.py", __DIR__)
  @wait_ms 10_000
  @ended ~w(completed failed interrupted cancelled)

  setup_all do
    HalC2.Prop.trap_real_clis(codex_command: ["python3", "-u", @fake_codex])
  end

  property "a Codex session's failures end their run and leave the next one working",
    numtests: HalC2.Prop.numtests(15),
    max_size: 8 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            start()
            {history, state, result} = run_commands(__MODULE__, cmds)
            HalC2.Prop.stop_services()
            HalC2.Prop.restore_env()

            (result == :ok)
            |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  defp start do
    home = HalC2.Prop.scratch_home("codex-liveness")
    work = Path.join(home, "work")
    File.mkdir_p!(work)
    File.mkdir_p!(Path.join(home, "codex"))
    {_, 0} = System.cmd("git", ~w(init -q -b main), cd: work)
    HalC2.Prop.put_env(:codex_command, ["python3", "-u", @fake_codex])
    HalC2.Prop.put_env(:codex_initialize_timeout_ms, 500)
    HalC2.Prop.put_system_env("CODEX_HOME", Path.join(home, "codex"))
    HalC2.Prop.put_system_env("FAKE_CODEX_LOG", Path.join(home, "codex-requests.log"))
    HalC2.Prop.put_system_env("FAKE_CODEX_TRACE", Path.join(home, "codex-trace.log"))
    HalC2.Prop.put_system_env("FAKE_CODEX_PROBE_HANG", nil)
    Process.put(:log, Path.join(home, "codex-requests.log"))
    Process.put(:trace, Path.join(home, "codex-trace.log"))

    HalC2.Prop.start_services([
      {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
      HalC2.Streams,
      HalC2.Shell,
      HalC2.Orchestration.TurnWatch,
      HalC2.Mcp,
      {Registry, keys: :unique, name: HalC2.Codex.Registry},
      Supervisor.child_spec({Registry, keys: :unique, name: HalC2.Claude.Registry},
        id: :claude_registry
      ),
      Supervisor.child_spec({Registry, keys: :unique, name: HalC2.Acp.Registry},
        id: :acp_registry
      ),
      Supervisor.child_spec({Registry, keys: :unique, name: HalC2.Pi.Registry},
        id: :pi_registry
      ),
      {DynamicSupervisor, name: HalC2.Codex.Supervisor, strategy: :one_for_one},
      HalC2.Settings
    ])

    :ok = HalC2.Streams.subscribe(@tid, self(), nil)

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.create",
        "threadId" => @tid,
        "projectId" => "project-1",
        "title" => "Codex",
        "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4"},
        "runtimeMode" => "full-access",
        "interactionMode" => "default",
        "worktreePath" => work
      })
  end

  # --- model ---------------------------------------------------------------------

  # n: the commands run so far, which number the messages.
  def initial_state, do: %{n: 0}

  def command(state) do
    n = state.n + 1

    frequency([
      {2, {:call, __MODULE__, :answer, [n]}},
      {1, {:call, __MODULE__, :hung_start, [n]}},
      {2, {:call, __MODULE__, :crash, [n, oneof([:reading, :writing, :runtime])]}},
      {1, {:call, __MODULE__, :unhandled_request, [n]}},
      {2, {:call, __MODULE__, :exit_unheard, [n]}},
      {2, {:call, __MODULE__, :exit_at_start, [n, oneof([:before_start, :writing_start])]}}
    ])
  end

  def precondition(state, {:call, _, _, [n | _]}), do: n == state.n + 1

  def next_state(state, _result, _call), do: %{state | n: state.n + 1}

  def postcondition(_state, {:call, _, command, _}, seen)
      when command in [:answer, :exit_unheard, :exit_at_start],
      do: seen.status == "completed" and seen.strays == [] and seen.sent == 1

  def postcondition(_state, {:call, _, :hung_start, _}, seen),
    do: seen.status == "failed" and seen.failure =~ "did not answer within" and seen.strays == []

  def postcondition(_state, {:call, _, :crash, _}, seen),
    do: seen.status == "failed" and seen.strays == []

  def postcondition(_state, {:call, _, :unhandled_request, _}, seen),
    do:
      seen.refused == -32603 and seen.same_session and seen.status == "interrupted" and
        seen.strays == []

  # --- commands ------------------------------------------------------------------

  # The user sends "hello n", which Codex answers.
  def answer(n) do
    text = "hello #{n}"
    text |> run_to_end() |> seen() |> Map.put(:sent, sent(text))
  end

  # The user sends "hello n", and the app-server the thread holds (if any) exits once the
  # runtime has found it running: on the last call before `turn/start`, or as `turn/start`
  # is written to it.
  def exit_at_start(n, at) do
    with pid when is_pid(pid) <- runtime(),
         conn when is_pid(conn) <- :sys.get_state(pid).conn do
      finish = GoneAtSend.finish(HalC2.Subprocess.os_pid(:sys.get_state(conn).sub))

      case at do
        :before_start -> GoneAtSend.after_answer(pid, conn, "config/read", finish)
        :writing_start -> GoneAtSend.at_write(conn, "turn/start", finish)
      end
    end

    answer(n)
  end

  # The app-server the thread holds (if any) exits, and the user sends "hello n" before the
  # runtime hears of it: the connection is held until the runtime has called it.
  def exit_unheard(n) do
    with pid when is_pid(pid) <- runtime(),
         conn when is_pid(conn) <- :sys.get_state(pid).conn do
      os_pid = HalC2.Subprocess.os_pid(:sys.get_state(conn).sub)
      :sys.suspend(conn)
      {_, 0} = System.cmd("kill", ["-9", Integer.to_string(os_pid)])
      :erlang.trace(conn, true, [:receive])
      sending = Task.async(fn -> Orchestration.dispatch(message("hello #{n}")) end)

      # A runtime that never calls it shows in the run.
      receive do
        {:trace, ^conn, :receive, {:"$gen_call", _, {:call, _, _}}} -> :ok
      after
        @wait_ms -> :ok
      end

      :sys.resume(conn)
      {:ok, _} = Task.await(sending, @wait_ms)
      text = "hello #{n}"
      run = await_run(text, &(&1["status"] in @ended))
      run |> seen() |> Map.put(:sent, sent(text))
    else
      _ -> answer(n)
    end
  end

  # The thread's next app-server never answers `initialize`: the run that waits on it
  # fails. The one it holds now (if any) goes first, so the next run starts another.
  def hung_start(n) do
    drop_app_server()
    HalC2.Prop.put_system_env("FAKE_CODEX_PROBE_HANG", "1")
    run = run_to_end("hello #{n}")
    HalC2.Prop.put_system_env("FAKE_CODEX_PROBE_HANG", nil)
    seen(run)
  end

  # While "wait n" runs, its connection's reader dies, its write raises, or the
  # runtime itself is killed.
  def crash(n, where) do
    text = "wait #{n}"
    {runtime, conn} = running(text)

    {victim, ref} =
      case where do
        :reading ->
          ref = Process.monitor(conn)
          Process.exit(:sys.get_state(conn).sub.reader, :kill)
          {conn, ref}

        :writing ->
          ref = Process.monitor(conn)
          spawn(fn -> Connection.call(conn, "model/list", %{"x" => {}}) end)
          {conn, ref}

        # Its app-server goes with it: the connection stops once that is done.
        :runtime ->
          ref = Process.monitor(conn)
          Process.exit(runtime, :kill)
          {conn, ref}
      end

    # A connection that outlives this shows in the run, which then never ends.
    receive do
      {:DOWN, ^ref, :process, ^victim, _} -> :ok
    after
      @wait_ms -> :ok
    end

    seen(await_run(text, &(&1["status"] in @ended)))
  end

  # While "wait n" runs, Codex asks for an approval the MC fails to handle: Codex is
  # told so, and the user then stops the run on the same session.
  def unhandled_request(n) do
    text = "wait #{n}"
    {runtime, conn} = running(text)
    id = "approval-broken-#{n}"
    request = {:request, id, "item/commandExecution/requestApproval", ["not", "a", "map"]}
    send(runtime, {:json_rpc, conn, request})
    refused = await_logged(&(&1["method"] == "error-response" and &1["params"]["id"] == id))
    same_session = Process.alive?(runtime) and :sys.get_state(runtime).conn == conn

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "run.interrupt",
        "threadId" => @tid,
        "runId" => run(text)["id"]
      })

    run = await_run(text, &(&1["status"] in @ended))

    code = get_in(refused || %{}, ["params", "error", "code"])
    run |> seen() |> Map.merge(%{refused: code, same_session: same_session})
  end

  # --- the real side ---------------------------------------------------------------

  defp run_to_end(text) do
    {:ok, _} = Orchestration.dispatch(message(text))
    await_run(text, &(&1["status"] in @ended))
  end

  # "text" is running on Codex: its runtime and the connection to its app-server.
  defp running(text) do
    {:ok, _} = Orchestration.dispatch(message(text))
    await_run(text, &(&1["status"] == "running"))
    runtime = runtime()
    {runtime, :sys.get_state(runtime).conn}
  end

  # The runtime's app-server exits between runs; the runtime has seen it go once
  # `:sys.get_state/1` returns.
  defp drop_app_server do
    with pid when is_pid(pid) <- runtime(),
         conn when is_pid(conn) <- :sys.get_state(pid).conn do
      Connection.stop(conn)
      :sys.get_state(pid)
    end
  end

  defp runtime do
    case Registry.lookup(HalC2.Codex.Registry, @tid) do
      [{pid, _}] -> pid
      [] -> nil
    end
  end

  defp seen(run),
    do: %{status: run["status"], failure: run["failure"] || "", strays: strays()}

  # How many times Codex was sent the message `text`: alone, or last, after what its
  # conversation missed (`HalC2.Orchestration.Handoff.prompt/2`), such as a run that failed
  # before Codex got it.
  defp sent(text) do
    Enum.count(read_lines(Process.get(:log)), fn request ->
      request["method"] == "turn/start" and
        Enum.any?(
          request["params"]["input"],
          &(&1["text"] == text or String.ends_with?(&1["text"] || "", "\n\n" <> text))
        )
    end)
  end

  # The app-servers this thread started that still run, but the one its runtime holds.
  defp strays do
    kept =
      with pid when is_pid(pid) <- runtime(),
           conn when is_pid(conn) <- :sys.get_state(pid).conn do
        HalC2.Subprocess.os_pid(:sys.get_state(conn).sub)
      end

    for %{"pid" => pid} <- read_lines(Process.get(:trace)), pid != kept, running?(pid), do: pid
  catch
    :exit, _ -> [:unknown]
  end

  defp running?(os_pid) do
    case File.read("/proc/#{os_pid}/stat") do
      {:ok, stat} -> not String.contains?(stat, ") Z ")
      {:error, _} -> false
    end
  end

  # The line of Codex's request log `found?` picks. The fake logs what it reads in
  # order, so once the runtime is past the request (`:sys.get_state/1`) and the fake
  # has answered a call sent after it, the line is there.
  defp await_logged(found?) do
    runtime = runtime()
    conn = :sys.get_state(runtime).conn
    {:ok, _} = Connection.call(conn, "model/list", %{}, @wait_ms)
    Enum.find(read_lines(Process.get(:log)), found?)
  catch
    :exit, _ -> nil
  end

  defp read_lines(path) do
    case File.read(path) do
      {:ok, text} -> text |> String.split("\n", trim: true) |> Enum.map(&JSON.decode!/1)
      _ -> []
    end
  end

  defp message(text),
    do: %{
      "type" => "message.dispatch",
      "threadId" => @tid,
      "messageId" => "message:#{text}",
      "text" => text,
      "attachments" => [],
      "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4"},
      "dispatchMode" => %{"type" => "queue_after_active"}
    }

  # The run of the message `text` once `done?` holds for it, or as it stands when it
  # never does: the postcondition then shows what it waited for.
  defp await_run(text, done?, deadline \\ nil) do
    deadline = deadline || System.monotonic_time(:millisecond) + @wait_ms
    run = run(text)

    if run != nil and done?.(run) do
      run
    else
      receive do
        {:hal_c2_stream, @tid, _} -> await_run(text, done?, deadline)
      after
        max(deadline - System.monotonic_time(:millisecond), 0) -> run || %{}
      end
    end
  end

  defp run(text) do
    state = HalC2.Streams.Server.state(HalC2.Streams.ensure(@tid))

    Enum.find(
      StreamState.list(state, "run"),
      &(&1["messageId"] == "message:#{text}" or &1["userMessageId"] == "message:#{text}")
    )
  end
end
