defmodule HalC2.AntigravityBackgroundPropTest do
  @moduledoc """
  A state machine over the commands Antigravity leaves running after its turn
  (`HalC2.Acp.ThreadRuntime`): a turn either finishes its command or leaves it
  running, the user stops a turn whose command runs, Antigravity later reports such a command ended (or reports one the MC
  does not hold), the user stops the thread between turns, the MC goes down and
  the next one adopts the program, which runs durable, and a turn in another
  runtime mode replaces the program with a new one.

  The promise: the thread shows as running exactly the commands left running, by a
  turn that finished or one the user stopped, and not reported ended since, across
  any number of restarts; a report for a command
  the MC does not hold ends nothing; a stop ends every one and closes the
  program; and a new program ends those the old one left running.

  Turns run on the scripted fake in `test/support/fake_acp_scripted.py`, answered
  at once. The ends of commands come between turns, which the test delivers to the
  runtime itself, as the connection would.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.Acp.ThreadRuntime
  alias HalC2.Orchestration
  alias HalC2.Orchestration.Recovery
  alias HalC2.StreamState
  alias HalC2.Subprocess.Durable

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  @tid "antigravity-background-thread"
  @script Path.expand("../../test/support/fake_acp_scripted.py", __DIR__)
  @model %{"instanceId" => "antigravity", "model" => "antigravity-default"}
  @wait_ms 10_000
  # More turns than a case's commands can send (`max_size` below).
  @turns 16

  property "the thread shows the commands Antigravity left running, through restarts and stops",
    numtests: HalC2.Prop.numtests(10),
    max_size: 12 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            start_case()
            {history, state, result} = run_commands(__MODULE__, cmds)
            HalC2.Prop.stop_services()
            Application.put_env(:hal_c2, :durable_programs, false)
            Recovery.leaving(false)
            HalC2.Acp.forget("antigravity")

            (result == :ok)
            |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  # --- model -------------------------------------------------------------------

  # open: the commands left running, by number; live: a program runs for the thread
  # (from its first turn until a stop); next: the next turn's number.
  def initial_state, do: %{open: [], live: false, next: 1}

  def command(state) do
    frequency(
      [
        {4, {:call, __MODULE__, :prompt, [state.next, boolean()]}},
        {2, {:call, __MODULE__, :cancel, [state.next]}}
      ] ++
        if(state.open != [],
          do: [
            {3, {:call, __MODULE__, :report, [oneof(state.open), oneof(~w(completed failed))]}},
            {1, {:call, __MODULE__, :stop, []}}
          ],
          else: []
        ) ++
        if(state.live,
          do: [
            {1, {:call, __MODULE__, :report, [:stray, "completed"]}},
            {2, {:call, __MODULE__, :restart, []}},
            {1, {:call, __MODULE__, :remode, [state.next, boolean()]}}
          ],
          else: []
        )
    )
  end

  def precondition(state, {:call, _, :prompt, [n, _]}), do: n == state.next
  def precondition(state, {:call, _, :cancel, [n]}), do: n == state.next
  def precondition(state, {:call, _, :report, [:stray, _]}), do: state.live
  def precondition(state, {:call, _, :report, [n, _]}), do: n in state.open
  def precondition(state, {:call, _, :stop, []}), do: state.open != []
  def precondition(state, {:call, _, :restart, []}), do: state.live
  def precondition(state, {:call, _, :remode, [n, _]}), do: state.live and n == state.next
  def precondition(_state, _call), do: false

  def next_state(state, _result, {:call, _, :prompt, [n, leave?]}),
    do: %{
      state
      | open: if(leave?, do: state.open ++ [n], else: state.open),
        live: true,
        next: n + 1
    }

  def next_state(state, _result, {:call, _, :cancel, [n]}),
    do: %{state | open: state.open ++ [n], live: true, next: n + 1}

  def next_state(state, _result, {:call, _, :report, [n, _]}),
    do: %{state | open: List.delete(state.open, n)}

  def next_state(state, _result, {:call, _, :stop, []}), do: %{state | open: [], live: false}
  def next_state(state, _result, {:call, _, :restart, []}), do: state

  def next_state(state, _result, {:call, _, :remode, [n, leave?]}),
    do: %{state | open: if(leave?, do: [n], else: []), next: n + 1}

  def postcondition(state, {:call, _, :stop, []} = call, seen),
    do: seen == %{open: next_state(state, nil, call).open, closed: true}

  def postcondition(state, {:call, _, _, _} = call, seen),
    do: seen == %{open: next_state(state, nil, call).open, closed: false}

  # --- commands ------------------------------------------------------------------

  def prompt(n, leave?) do
    send_message(n, if(leave?, do: "leave-#{n}-please", else: "finish-#{n}-please"))
    await_until(fn -> runs_settled?(n) end)
    seen()
  end

  defp send_message(n, text) do
    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "message.dispatch",
        "threadId" => @tid,
        "messageId" => "m#{n}",
        "text" => text,
        "attachments" => [],
        "modelSelection" => @model,
        "dispatchMode" => %{"type" => "start_immediately"}
      })
  end

  # The user stops a turn while its command runs; Antigravity confirms the stop.
  def cancel(n) do
    send_message(n, "cancel-#{n}-please")
    await_until(fn -> n in open() end)
    {:ok, _} = Orchestration.dispatch(%{"type" => "run.interrupt", "threadId" => @tid})
    await_until(fn -> runs_settled?(n) end)
    seen()
  end

  # The thread's runtime mode changes, so its next turn starts a new program in
  # place of the one that left its commands running.
  def remode(n, leave?) do
    thread = HalC2.Streams.Server.state(HalC2.Streams.ensure(@tid)) |> StreamState.get("thread")

    mode =
      if thread[@tid]["runtimeMode"] == "full-access",
        do: "approval-required",
        else: "full-access"

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.runtime-mode.set",
        "threadId" => @tid,
        "runtimeMode" => mode
      })

    prompt(n, leave?)
  end

  # Antigravity reports a command ended: one it left running, or one the MC does not hold.
  def report(n, status) do
    {pid, state} = runtime()
    id = if n == :stray, do: "cmd-999", else: "cmd-#{n}"

    params = %{
      "sessionId" => state.session_id,
      "update" => %{"sessionUpdate" => "tool_call_update", "toolCallId" => id, "status" => status}
    }

    send(pid, {:json_rpc, state.conn, {:notification, "session/update", params}})
    :sys.get_state(pid)
    await_until(fn -> open() == expected_after_report(n) end)
    seen()
  end

  defp expected_after_report(:stray), do: open()
  defp expected_after_report(n), do: List.delete(open(), n)

  # Between turns, the user's stop ends the work and the program with it.
  def stop do
    {pid, %{conn: conn}} = runtime()
    ref = Process.monitor(conn)
    {:ok, _} = Orchestration.dispatch(%{"type" => "run.interrupt", "threadId" => @tid})

    receive do
      {:DOWN, ^ref, :process, _, _} -> :ok
    after
      @wait_ms -> raise "the connection outlived the stop"
    end

    await_until(fn -> open() == [] end)
    :sys.get_state(pid)
    Map.put(seen(), :closed, match?({_, %{conn: nil}}, runtime()) or runtime() == nil)
  end

  # The MC goes down, and the next one adopts the program from its checkpoint.
  def restart do
    {runtime, %{conn: conn}} = runtime()
    ref = Process.monitor(conn)
    Recovery.leaving(true)
    GenServer.stop(runtime, :shutdown)

    receive do
      {:DOWN, ^ref, :process, _, _} -> :ok
    after
      @wait_ms -> raise "the connection outlived its runtime"
    end

    Recovery.leaving(false)
    :ok = ThreadRuntime.adopt(@tid, Map.fetch!(Durable.survivors_peek(), @tid))
    seen()
  end

  # --- the real side ---------------------------------------------------------------

  defp seen, do: %{open: open(), closed: false}

  # The commands the thread shows running, by number.
  defp open do
    HalC2.Streams.Server.state(HalC2.Streams.ensure(@tid))
    |> StreamState.list("turn-item")
    |> Enum.filter(&(&1["type"] == "command_execution" and &1["status"] in ~w(pending running)))
    |> Enum.map(fn item ->
      [_, n] = Regex.run(~r/cmd-(\d+)/, inspect(item)) || raise(inspect(item))
      String.to_integer(n)
    end)
    |> Enum.sort()
  end

  defp runs_settled?(n) do
    runs = HalC2.Streams.Server.state(HalC2.Streams.ensure(@tid)) |> StreamState.list("run")

    length(runs) >= n and Enum.all?(runs, &(&1["status"] in ~w(completed interrupted failed))) and
      match?({_, %{turn: nil}}, runtime())
  end

  defp runtime do
    case Registry.lookup(HalC2.Acp.Registry, @tid) do
      [{pid, _}] -> {pid, :sys.get_state(pid)}
      [] -> nil
    end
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

  # A turn runs its command: one it finishes, or one left running as it answers or as
  # the user stops it.
  defp turn(n, how) do
    call = %{
      "sessionUpdate" => "tool_call",
      "toolCallId" => "cmd-#{n}",
      "title" => "cmd-#{n}",
      "kind" => "execute",
      "status" => "in_progress",
      "rawInput" => %{"command" => "cmd-#{n}"}
    }

    finish = %{
      "sessionUpdate" => "tool_call_update",
      "toolCallId" => "cmd-#{n}",
      "status" => "completed"
    }

    rest =
      case how do
        "finish" -> [%{"update" => finish}, %{"text" => "done #{n}"}]
        "leave" -> [%{"text" => "done #{n}"}]
        "cancel" -> [%{"waitCancel" => true}]
      end

    %{"match" => "#{how}-#{n}-please", "steps" => [%{"update" => call} | rest]}
  end

  defp start_case do
    home = HalC2.Prop.scratch_home("antigravity-background")
    work = Path.join(home, "work")
    File.mkdir_p!(work)
    {_, 0} = System.cmd("git", ~w(init -q -b main), cd: work)
    {:ok, _} = Application.ensure_all_started(:erlexec)
    # Durable, so the program outlives the MC that started it (`restart/0`).
    Application.put_env(:hal_c2, :durable_programs, true)

    fake = Path.join(home, "fake")
    File.mkdir_p!(fake)
    turns = for n <- 1..@turns, how <- ~w(finish leave cancel), do: turn(n, how)

    File.write!(
      Path.join(fake, "config.json"),
      JSON.encode!(%{"googleAuth" => true, "turns" => turns})
    )

    bin = Path.join([fake, "bin", "agy_acp_server.par"])
    File.mkdir_p!(Path.dirname(bin))

    File.write!(bin, """
    #!/bin/sh
    export FAKE_DIR='#{fake}' FAKE_BIN="$0"
    exec python3 -u '#{@script}' "$@"
    """)

    File.chmod!(bin, 0o755)
    harness = Path.join(Path.dirname(bin), "localharness_external")
    File.write!(harness, "#!/bin/sh\n")
    File.chmod!(harness, 0o755)

    HalC2.Prop.start_services([
      {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
      HalC2.Streams,
      HalC2.Shell,
      HalC2.Orchestration.TurnWatch,
      HalC2.Mcp,
      Supervisor.child_spec({Registry, keys: :unique, name: HalC2.Codex.Registry},
        id: :codex_registry
      ),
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
      HalC2.Settings,
      HalC2.Acp.UrlAuth
    ])

    token = HalC2.Acp.Antigravity.token_path("antigravity")
    File.mkdir_p!(Path.dirname(token))
    File.write!(token, JSON.encode!(%{"account" => "user@example.com"}))
    HalC2.Acp.forget("antigravity")
    {settings, version} = HalC2.Settings.get()

    {:ok, _} =
      HalC2.Settings.put(
        put_in(settings, [Access.key("providers", %{}), Access.key("antigravity", %{})], %{
          "enabled" => true,
          "binaryPath" => bin
        }),
        version
      )

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.create",
        "threadId" => @tid,
        "projectId" => "project-1",
        "title" => "Antigravity commands",
        "modelSelection" => @model,
        "runtimeMode" => "full-access",
        "interactionMode" => "default",
        "worktreePath" => work
      })

    :ok = HalC2.Streams.subscribe(@tid, self(), nil)
  end
end
