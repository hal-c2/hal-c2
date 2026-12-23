defmodule HalC2.CopilotIdlePropTest do
  import HalC2.Test.Shell, only: [sh: 1]

  @moduledoc """
  A state machine over GitHub Copilot turns (`HalC2.Acp.ThreadRuntime`), whose prompts
  Copilot answers only once its background shells exit: a turn ends by Copilot's own
  idle event or by the prompt's answer, whichever comes first, with an interrupt in
  between if the user stops the turn.

  The promise: every turn ends exactly once, and only by an idle of Copilot's own
  session, not a stopped one's, that follows Copilot starting on that turn's prompt.
  A subagent's idle, another session's, one left over from the turn before, and the
  late answer of a prompt an idle already settled end nothing.

  Turns run on the scripted fake in `test/support/fake_acp_scripted.py`: each turn's
  prompt waits for a release file, so the test chooses when Copilot answers it, and
  plays the session events itself, as the connection would deliver them.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.{Orchestration, StreamState}

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  @tid "copilot-idle-thread"
  @script Path.expand("../../test/support/fake_acp_scripted.py", __DIR__)
  @model %{"instanceId" => "copilot", "model" => "fake/one"}
  @active ~w(preparing starting running waiting)
  @wait_ms 10_000
  # More turns than a case's commands can send (`max_size` below).
  @turns 16

  # What Copilot says, as {event, the fields beside its own session's}.
  @events %{
    start: {"assistant.turn_start", %{}},
    subagent_start: {"assistant.turn_start", %{"agentId" => "sub-1"}},
    idle: {"assistant.idle", %{}},
    aborted_idle: {"assistant.idle", %{"data" => %{"aborted" => true}}},
    subagent_idle: {"assistant.idle", %{"agentId" => "sub-1"}},
    other_idle: {"assistant.idle", %{"sessionId" => "another-session"}}
  }

  property "a Copilot turn ends once, by its own idle or answer, never another's",
    numtests: HalC2.Prop.numtests(15),
    max_size: 14 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            start_case()
            Application.put_env(:hal_c2, :acp_cancel_timeout_ms, 3_600_000)
            {history, state, result} = run_commands(__MODULE__, cmds)
            HalC2.Prop.stop_services()
            Application.delete_env(:hal_c2, :acp_cancel_timeout_ms)
            Application.delete_env(:hal_c2, :acp_commands)
            HalC2.Acp.forget("copilot")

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

  # runs: every turn's status, in the order sent; current: the running turn's number;
  # started: Copilot started on its prompt; interrupted: the user stopped it;
  # unanswered: the turns whose prompt the fake has not answered yet, oldest first.
  def initial_state,
    do: %{runs: [], current: nil, started: false, interrupted: false, unanswered: [], next: 1}

  def command(state) do
    frequency(
      [
        {3, {:call, __MODULE__, :event, [oneof([:start, :idle])]}},
        {2, {:call, __MODULE__, :event, [oneof(Map.keys(@events))]}}
      ] ++
        if(state.current == nil,
          do: [{5, {:call, __MODULE__, :send, [state.next]}}],
          else: []
        ) ++
        case state.unanswered do
          [n | _] -> [{2, {:call, __MODULE__, :answer, [n, n == state.current]}}]
          [] -> []
        end ++
        if(state.current != nil and not state.interrupted,
          do: [{1, {:call, __MODULE__, :interrupt, []}}],
          else: []
        )
    )
  end

  def precondition(state, {:call, _, :send, [n]}),
    do: state.current == nil and n == state.next

  def precondition(state, {:call, _, :answer, [n, running?]}),
    do: List.first(state.unanswered) == n and running? == (n == state.current)

  def precondition(state, {:call, _, :interrupt, []}),
    do: state.current != nil and not state.interrupted

  def precondition(_state, {:call, _, :event, [_]}), do: true

  def next_state(state, _result, {:call, _, :send, [n]}) do
    %{
      state
      | runs: state.runs ++ ["running"],
        current: n,
        started: false,
        interrupted: false,
        unanswered: state.unanswered ++ [n],
        next: n + 1
    }
  end

  def next_state(%{current: nil} = state, _result, {:call, _, :event, [_]}), do: state
  def next_state(state, _result, {:call, _, :event, [:start]}), do: %{state | started: true}
  def next_state(%{started: true} = state, _, {:call, _, :event, [:idle]}), do: end_turn(state)
  def next_state(state, _result, {:call, _, :event, [_]}), do: state

  def next_state(state, _result, {:call, _, :answer, [_, running?]}) do
    state = %{state | unanswered: tl(state.unanswered)}
    if running?, do: end_turn(state), else: state
  end

  def next_state(state, _result, {:call, _, :interrupt, []}), do: %{state | interrupted: true}

  defp end_turn(state) do
    status = if state.interrupted, do: "interrupted", else: "completed"
    %{state | runs: List.replace_at(state.runs, state.current - 1, status), current: nil}
  end

  def postcondition(state, {:call, _, _, _} = call, seen),
    do: seen == next_state(state, nil, call).runs

  # --- commands ------------------------------------------------------------------

  def send(n) do
    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "message.dispatch",
        "threadId" => @tid,
        "messageId" => "m#{n}",
        "text" => "turn-#{n}-please",
        "attachments" => [],
        "modelSelection" => @model,
        "dispatchMode" => %{"type" => "start_immediately"}
      })

    await_until(fn ->
      match?({_pid, %{prompt: prompt}} when prompt not in [nil, false], runtime()) and
        length(observed()) >= n and List.last(observed()) == "running"
    end)

    observed()
  end

  def event(name) do
    with {pid, state} <- runtime() do
      {type, fields} = @events[name]
      params = Map.merge(%{"sessionId" => state.session_id, "type" => type}, fields)
      note = {:notification, "github.com/copilot/sessionEvent", params}
      Kernel.send(pid, {:json_rpc, state.conn, note})
    end

    settled()
  end

  # A late answer is dropped whenever it lands, so there is nothing to wait for.
  def answer(n, running?) do
    File.write!(Path.join(Process.get(:fake_dir), "answer-#{n}"), "")
    if running?, do: await_until(fn -> match?({_pid, %{turn: nil}}, runtime()) end)
    settled()
  end

  def interrupt do
    {:ok, _} = Orchestration.dispatch(%{"type" => "run.interrupt", "threadId" => @tid})
    await_until(fn -> match?({_pid, %{interrupted: true}}, runtime()) end)
    settled()
  end

  # --- the real side ---------------------------------------------------------------

  # The stream's runs once it agrees with the runtime on whether a turn is running: an
  # ended turn's status can lag behind its checkpoint.
  defp settled do
    await_until(fn ->
      active? = "running" in observed()

      case runtime() do
        {_pid, %{turn: turn}} when turn != nil -> active?
        _ -> not active?
      end
    end)

    observed()
  end

  defp runtime do
    case Registry.lookup(HalC2.Acp.Registry, @tid) do
      [{pid, _}] -> {pid, :sys.get_state(pid)}
      [] -> nil
    end
  end

  # Every run's status in order; an active run reads as "running", whatever its phase.
  defp observed do
    HalC2.Streams.Server.state(HalC2.Streams.ensure(@tid))
    |> StreamState.list("run")
    |> Enum.sort_by(& &1["ordinal"])
    |> Enum.map(&if(&1["status"] in @active, do: "running", else: &1["status"]))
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

  defp start_case do
    home = HalC2.Prop.scratch_home("copilot-idle")
    work = Path.join(home, "work")
    fake = Path.join(home, "fake")
    File.mkdir_p!(work)
    File.mkdir_p!(fake)
    {_, 0} = System.cmd("git", ~w(init -q -b main), cd: work)
    {:ok, _} = Application.ensure_all_started(:erlexec)
    Process.put(:fake_dir, fake)

    turns =
      for n <- 1..@turns do
        %{
          "match" => "turn-#{n}-please",
          "steps" => [%{"waitFile" => "answer-#{n}"}, %{"text" => "done #{n}"}]
        }
      end

    File.write!(Path.join(fake, "config.json"), JSON.encode!(%{"turns" => turns}))
    bin = Path.join(fake, "copilot")

    File.write!(bin, """
    #!/bin/sh
    export FAKE_DIR=#{sh(fake)} FAKE_BIN="$0"
    exec python3 -u #{sh(@script)} "$@"
    """)

    File.chmod!(bin, 0o755)
    Application.put_env(:hal_c2, :acp_commands, %{"copilot" => [bin]})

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

    HalC2.Acp.forget("copilot")
    {settings, version} = HalC2.Settings.get()

    instance = %{
      "driver" => "acpRegistry",
      "enabled" => true,
      "config" => %{"agentId" => "github-copilot-cli"}
    }

    {:ok, _} =
      HalC2.Settings.put(
        Map.put(settings, "providerInstances", %{"copilot" => instance}),
        version
      )

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.create",
        "threadId" => @tid,
        "projectId" => "project-1",
        "title" => "Copilot turns",
        "modelSelection" => @model,
        "runtimeMode" => "full-access",
        "interactionMode" => "default",
        "worktreePath" => work
      })

    :ok = HalC2.Streams.subscribe(@tid, self(), nil)
  end
end
