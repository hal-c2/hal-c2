defmodule HalC2.CodexMcpNoticePropTest do
  @moduledoc """
  A state machine over the MCP servers of a Codex thread that fail to start
  (`HalC2.Codex.ThreadRuntime`, `mcpServer/startupStatus/updated`): Codex reports each
  server starting, ready, failed or cancelled at any time, during a turn or between turns,
  while the user starts turns and Codex ends them.

  The promise: a server that failed to start is said in the thread once per try, with the
  error Codex gave, in the turn under way or else in the next one, unless the server
  started since. A report repeated, or another turn, says nothing twice.

  The turns run on the fake app-server in `test/support/fake_codex.py`, which leaves a turn
  saying "wait" open; the reports are sent to the runtime as its connection sends them.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.{Orchestration, StreamState}

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  @tid "codex-mcp-notice"
  @fake_codex Path.expand("../../test/support/fake_codex.py", __DIR__)
  @wait_ms HalC2.Test.Wait.ms()
  @selection %{"instanceId" => "codex", "model" => "gpt-5.4"}
  @servers ~w(files search)

  property "a Codex MCP server that fails to start is said once per try",
    numtests: HalC2.Prop.numtests(20),
    max_size: 16 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        {history, state, result} =
          try do
            start()
            run_commands(__MODULE__, cmds)
          after
            HalC2.Prop.stop_services()
          end

        (result == :ok)
        |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
        |> aggregate(command_names(cmds))
      end
    end
  end

  defp start do
    home = HalC2.Prop.scratch_home("codex-mcp-notice")
    work = Path.join(home, "work")
    File.mkdir_p!(work)
    {_, 0} = System.cmd("git", ~w(init -q -b main), cd: work)
    codex = Path.join(home, "codex")

    File.write!(codex, """
    #!/bin/sh
    exec python3 -u #{@fake_codex} "$@"
    """)

    File.chmod!(codex, 0o755)
    HalC2.Prop.put_env(:codex_command, [codex])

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
        "modelSelection" => @selection,
        "runtimeMode" => "full-access",
        "interactionMode" => "default",
        "worktreePath" => work
      })

    Process.put(:turns, 0)
    start_turn()
  end

  # --- model ---------------------------------------------------------------------

  # turn: the turns started so far; running: whether the last still runs. failed: the
  # servers whose last report is a failure, with its error and whether a turn said it.
  # said: every notice so far, as {turn, server, error}.
  def initial_state, do: %{turn: 1, running: true, failed: %{}, said: []}

  def command(state) do
    turn =
      if state.running,
        do: {:call, __MODULE__, :end_turn, []},
        else: {:call, __MODULE__, :start_turn, []}

    frequency([
      {2, turn},
      {4, {:call, __MODULE__, :report, [oneof(@servers), "failed", error()]}},
      {2, {:call, __MODULE__, :report, [oneof(@servers), started(), nil]}}
    ])
  end

  defp error, do: oneof(["no such command", "timed out", "  ", nil])
  defp started, do: oneof(["starting", "ready", "cancelled"])

  def precondition(state, {:call, _, :end_turn, []}), do: state.running
  def precondition(state, {:call, _, :start_turn, []}), do: not state.running
  def precondition(_state, _call), do: true

  def next_state(state, _result, {:call, _, :end_turn, []}), do: %{state | running: false}

  def next_state(state, _result, {:call, _, :start_turn, []}),
    do: say(%{state | turn: state.turn + 1, running: true})

  # Codex says a failure again without trying again: nothing new.
  def next_state(state, _result, {:call, _, :report, [name, "failed", error]}),
    do: say(%{state | failed: Map.put_new(state.failed, name, {words(name, error), false})})

  def next_state(state, _result, {:call, _, :report, [name, _status, _error]}),
    do: %{state | failed: Map.delete(state.failed, name)}

  defp say(%{running: false} = state), do: state

  defp say(state) do
    new = for {name, {error, false}} <- state.failed, do: {state.turn, name, error}
    failed = Map.new(state.failed, fn {name, {error, _}} -> {name, {error, true}} end)
    %{state | failed: failed, said: state.said ++ new}
  end

  defp words(name, error) when error in ["  ", nil], do: "MCP server #{name} failed to start."
  defp words(_name, error), do: error

  def postcondition(state, call, seen) do
    now = next_state(state, seen, call)
    seen == Enum.sort(for {turn, name, error} <- now.said, do: {turn, title(name), error})
  end

  defp title(name), do: "MCP server #{name} failed to start"

  # --- commands --------------------------------------------------------------------

  def report(name, status, error) do
    notify("mcpServer/startupStatus/updated", %{
      "name" => name,
      "status" => status,
      "error" => error
    })

    notices()
  end

  def end_turn do
    notify("turn/completed", %{
      "turn" => %{"id" => Process.get(:native_turn), "status" => "completed"}
    })

    await_until(fn -> run()["status"] == "completed" end)
    notices()
  end

  def start_turn do
    turn = Process.get(:turns) + 1
    Process.put(:turns, turn)

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "message.dispatch",
        "threadId" => @tid,
        "messageId" => "m#{turn}",
        "text" => "wait for it",
        "attachments" => [],
        "modelSelection" => @selection,
        "dispatchMode" => %{"type" => "start_immediately"}
      })

    previous = Process.get(:native_turn)

    await_until(fn ->
      with {_, %{turn: %{native_turn_id: native}}} when is_binary(native) and native != previous <-
             runtime(),
           "running" <- run()["status"] do
        Process.put(:native_turn, native)
      else
        _ -> false
      end
    end)

    notices()
  end

  defp notify(method, params) do
    {pid, %{conn: conn}} = runtime()
    send(pid, {:json_rpc, conn, {:notification, method, params}})
    GenServer.call(pid, :settle)
  end

  # --- observation -------------------------------------------------------------------

  # Every notice about an MCP server, as {turn, title, message}.
  defp notices do
    state = current()

    turns =
      for run <- StreamState.list(state, "run"), into: %{}, do: {run["id"], run["ordinal"]}

    Enum.sort(
      for %{"type" => "system_notice", "title" => "MCP server" <> _ = title} = item <-
            StreamState.list(state, "turn-item"),
          do: {turns[item["runId"]], title, item["message"]}
    )
  end

  # The run of the last turn started.
  defp run do
    current() |> StreamState.list("run") |> Enum.find(&(&1["ordinal"] == Process.get(:turns)))
  end

  defp runtime do
    case Registry.lookup(HalC2.Codex.Registry, @tid) do
      [{pid, _}] -> {pid, :sys.get_state(pid)}
      [] -> nil
    end
  catch
    :exit, _ -> nil
  end

  defp await_until(fun, deadline \\ nil) do
    deadline = deadline || System.monotonic_time(:millisecond) + @wait_ms

    if fun.() do
      :ok
    else
      receive do
        {:hal_c2_stream, @tid, _} -> await_until(fun, deadline)
      after
        max(deadline - System.monotonic_time(:millisecond), 0) -> :timeout
      end
    end
  end

  defp current, do: HalC2.Streams.Server.state(HalC2.Streams.ensure(@tid))
end
