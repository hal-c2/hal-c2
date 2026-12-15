defmodule HalC2.CodexTrafficFailurePropTest do
  @moduledoc """
  A state machine over one Codex thread (`HalC2.Codex.ThreadRuntime`) whose app-server
  may start without answering initialize, and whose traffic the runtime may fail to
  handle: a request it cannot read (an approval with params that are not an object)
  or a notification it cannot read.

  The thread may also be settled between turns.

  The promise:

    * A start that gets no answer to initialize fails its run, and the next turn starts a
      fresh app-server that answers it.
    * A request the runtime fails on is answered with an error and the session goes on:
      the waiting turn still runs, and later turns use the same app-server.
    * A notification the runtime fails on ends the session: the app-server is stopped,
      a waiting turn fails with the error, and the next turn starts a fresh app-server.
    * Settling the thread stops its idle app-server at once; the next turn starts a
      fresh one.

  The turns run on the fake app-server in `test/support/fake_codex.py`: a turn saying
  "wait" stays open, any other is answered at once, and a "hang-initialize" file in the
  working directory leaves initialize unanswered.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.{Orchestration, StreamState}
  alias HalC2.JsonRpc.Connection

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  @tid "codex-thread"
  @fake_codex Path.expand("../../test/support/fake_codex.py", __DIR__)
  @wait_ms 10_000
  @env ~w(CODEX_HOME)

  setup_all do
    HalC2.Prop.trap_real_clis(codex_command: ["python3", "-u", @fake_codex])
  end

  property "Codex traffic the runtime fails on never leaves a turn or a request hanging",
    numtests: HalC2.Prop.numtests(10),
    max_size: 8 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        saved = Map.new(@env, &{&1, System.get_env(&1)})
        start()
        {history, state, result} = run_commands(__MODULE__, cmds)
        HalC2.Prop.stop_services()
        Application.delete_env(:hal_c2, :codex_initialize_timeout_ms)

        for {name, value} <- saved,
            do: if(value, do: System.put_env(name, value), else: System.delete_env(name))

        (result == :ok)
        |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
        |> aggregate(command_names(cmds))
      end
    end
  end

  defp start do
    home = HalC2.Prop.scratch_home("codex-traffic-failure")
    work = Path.join(home, "work")
    File.mkdir_p!(work)
    File.mkdir_p!(Path.join(home, "codex"))
    {_, 0} = System.cmd("git", ~w(init -q -b main), cd: work)
    Application.put_env(:hal_c2, :codex_command, ["python3", "-u", @fake_codex])
    System.put_env("CODEX_HOME", Path.join(home, "codex"))
    Process.put(:work, work)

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

  # up: the result of the turn that started the app-server still serving the thread
  # (opaque here; its `os_pid` is read in postconditions), or nil with none.
  # waiting: the open "wait" turn's text, or nil.
  def initial_state, do: %{n: 1, up: nil, waiting: nil}

  def command(%{n: n, waiting: nil, up: nil}),
    do:
      oneof([
        {:call, __MODULE__, :answer, [n]},
        {:call, __MODULE__, :wait, [n]},
        {:call, __MODULE__, :hung_start, [n]}
      ])

  def command(%{n: n, waiting: nil}),
    do:
      oneof([
        {:call, __MODULE__, :answer, [n]},
        {:call, __MODULE__, :wait, [n]},
        {:call, __MODULE__, :bad_notification, [nil]},
        {:call, __MODULE__, :settle, []}
      ])

  def command(%{waiting: text}),
    do:
      oneof([
        {:call, __MODULE__, :stop, [text]},
        {:call, __MODULE__, :bad_request, []},
        {:call, __MODULE__, :bad_notification, [text]}
      ])

  def precondition(state, {:call, _, kind, [n]}) when kind in [:answer, :wait],
    do: state.waiting == nil and n == state.n

  def precondition(state, {:call, _, :hung_start, [n]}),
    do: state.waiting == nil and state.up == nil and n == state.n

  def precondition(state, {:call, _, :stop, [text]}),
    do: text != nil and text == state.waiting

  def precondition(state, {:call, _, :bad_request, []}), do: state.waiting != nil
  def precondition(state, {:call, _, :settle, []}), do: state.up != nil and state.waiting == nil

  def precondition(state, {:call, _, :bad_notification, [text]}),
    do: state.up != nil and text == state.waiting

  def next_state(state, result, {:call, _, :answer, _}),
    do: %{state | n: state.n + 1, up: state.up || result}

  def next_state(state, result, {:call, _, :wait, [n]}),
    do: %{state | n: state.n + 1, up: state.up || result, waiting: "wait #{n}"}

  def next_state(state, _result, {:call, _, :hung_start, _}), do: %{state | n: state.n + 1}
  def next_state(state, _result, {:call, _, :stop, _}), do: %{state | waiting: nil}
  def next_state(state, _result, {:call, _, :bad_request, _}), do: state

  def next_state(state, _result, {:call, _, :settle, _}), do: %{state | up: nil}

  def next_state(state, _result, {:call, _, :bad_notification, _}),
    do: %{state | up: nil, waiting: nil}

  def postcondition(state, {:call, _, :answer, _}, seen),
    do: seen.status == "completed" and same_app_server?(state, seen)

  def postcondition(state, {:call, _, :wait, _}, seen),
    do: seen.status == "running" and same_app_server?(state, seen)

  def postcondition(_state, {:call, _, :hung_start, _}, seen),
    do:
      seen.status == "failed" and
        seen.error == "Codex could not start: the app-server did not answer within 200 ms."

  def postcondition(_state, {:call, _, :stop, _}, seen), do: seen.status == "interrupted"

  def postcondition(state, {:call, _, :bad_request, _}, seen),
    do:
      match?({:error, %{"code" => -32603}}, seen.answer) and seen.status == "running" and
        seen.os_pid == state.up.os_pid

  def postcondition(_state, {:call, _, :settle, _}, seen), do: seen.down

  def postcondition(_state, {:call, _, :bad_notification, [text]}, seen),
    do:
      seen.down and
        if(text,
          do:
            seen.status == "failed" and
              seen.error == "HAL-C2 failed to handle a Codex message (thread/started).",
          else: true
        )

  # A running app-server goes on serving the thread; with none, a fresh one starts.
  defp same_app_server?(%{up: nil}, seen), do: is_integer(seen.os_pid)
  defp same_app_server?(%{up: up}, seen), do: seen.os_pid == up.os_pid

  # --- commands ------------------------------------------------------------------

  # The user sends "hello n", which Codex answers.
  def answer(n) do
    text = "hello #{n}"
    {:ok, _} = Orchestration.dispatch(message(text))
    run = await_run(text, &(&1["status"] in ~w(completed failed interrupted cancelled)))
    %{status: run["status"], os_pid: os_pid()}
  end

  # The user sends "wait n", a turn that stays open.
  def wait(n) do
    text = "wait #{n}"
    {:ok, _} = Orchestration.dispatch(message(text))
    run = await_run(text, &(&1["status"] != "starting"))
    %{status: run["status"], os_pid: os_pid()}
  end

  # "hello n" goes to an app-server that never answers initialize.
  def hung_start(n) do
    text = "hello #{n}"
    hang = Path.join(Process.get(:work), "hang-initialize")
    File.write!(hang, "")
    Application.put_env(:hal_c2, :codex_initialize_timeout_ms, 200)
    {:ok, _} = Orchestration.dispatch(message(text))
    run = await_run(text, &(&1["status"] in ~w(completed failed interrupted cancelled)))
    File.rm!(hang)
    Application.delete_env(:hal_c2, :codex_initialize_timeout_ms)
    %{status: run["status"], error: last_error()}
  end

  def stop(text) do
    run = run(text)

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "run.interrupt",
        "threadId" => @tid,
        "runId" => run["id"]
      })

    %{status: await_run(text, &(&1["status"] != "running"))["status"]}
  end

  # Codex asks for an approval whose params are not an object.
  def bad_request do
    {runtime, conn} = runtime()
    :erlang.trace(conn, true, [:receive])

    send(
      runtime,
      {:json_rpc, conn, {:request, "bad-1", "item/commandExecution/requestApproval", ["x"]}}
    )

    answer =
      receive do
        {:trace, ^conn, :receive, {:"$gen_cast", {:respond, "bad-1", reply}}} -> reply
      after
        @wait_ms -> :no_answer
      end

    :erlang.trace(conn, false, [:receive])
    {_runtime, current} = runtime()
    running = Enum.find(StreamState.list(stream(), "run"), &(&1["status"] == "running"))

    %{
      answer: answer,
      status: running && running["status"],
      os_pid: current == conn && Connection.os_pid(conn)
    }
  end

  # Codex reports a thread whose description is not an object.
  def bad_notification(text) do
    {runtime, conn} = runtime()
    ref = Process.monitor(conn)
    send(runtime, {:json_rpc, conn, {:notification, "thread/started", %{"thread" => ["x"]}}})

    down =
      receive do
        {:DOWN, ^ref, :process, ^conn, _} -> true
      after
        @wait_ms -> false
      end

    run = if text, do: await_run(text, &(&1["status"] != "running")), else: %{}
    %{down: down, status: run["status"], error: last_error()}
  end

  # The user settles the thread, which stops its idle app-server.
  def settle do
    {_runtime, conn} = runtime()
    ref = Process.monitor(conn)
    {:ok, _} = Orchestration.dispatch(%{"type" => "thread.settle", "threadId" => @tid})

    down =
      receive do
        {:DOWN, ^ref, :process, ^conn, _} -> true
      after
        @wait_ms -> false
      end

    %{down: down}
  end

  # --- the real side ---------------------------------------------------------------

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

  defp runtime do
    [{pid, _}] = Registry.lookup(HalC2.Codex.Registry, @tid)
    {pid, :sys.get_state(pid).conn}
  end

  defp os_pid do
    case runtime() do
      {_pid, conn} when is_pid(conn) -> Connection.os_pid(conn)
      _ -> nil
    end
  end

  defp stream, do: HalC2.Streams.Server.state(HalC2.Streams.ensure(@tid))

  defp last_error,
    do: stream() |> StreamState.list("provider-session") |> Enum.find_value(& &1["lastError"])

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
    Enum.find(
      StreamState.list(stream(), "run"),
      &(&1["messageId"] == "message:#{text}" or &1["userMessageId"] == "message:#{text}")
    )
  end
end
