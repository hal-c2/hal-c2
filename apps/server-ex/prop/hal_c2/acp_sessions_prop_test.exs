defmodule HalC2.AcpSessionsPropTest do
  @moduledoc """
  An ACP agent's session across its processes: turns, turns the user stops once or twice,
  with an agent that confirms the stop or never does, releases of the idle agent and
  crashes of the thread's runtime. An agent started again loads the session, replaying it,
  and answers the load or not. Whatever the order:

  - every turn runs on the one session, in the mode picked for it, whatever mode the agent
    reported while it opened the session;
  - an agent is started, and the session loaded, only when none runs;
  - a stopped turn is interrupted with the tool it had open, says once how it was stopped,
    and only an agent that never confirmed it is stopped with it;
  - neither what a load replays nor what still comes of a stopped turn shows in the thread
    or starts a run.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.JsonRpc.Connection
  alias HalC2.{Orchestration, StreamState}

  @moduletag timeout: :infinity
  @tid "sessions-thread"
  @instance "acpRegistry_sessions"
  @fake Path.expand("../../test/support/fake_acme_agent.py", __DIR__)
  # As `HalC2.AcpEndingPropTest`'s: only a bound, for a busy disk.
  @wait_ms 120_000
  @unconfirmed "Stopped by user; the agent did not acknowledge cancellation before the interrupt timeout"

  property "an agent's session goes on over stops and restarts, and shows nothing twice",
    numtests: HalC2.Prop.numtests(12),
    max_size: 10 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            start_case()

            try do
              {history, state, result} = run_commands(__MODULE__, cmds)

              (result == :ok)
              |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
              |> aggregate(command_names(cmds))
            after
              end_case()
            end
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  # --- model: the turns sent, whether an agent runs, and whether it told the MC its modes

  def initial_state, do: %{turns: 0, running: false, modes: false}

  def command(state) do
    frequency([
      {4, {:call, __MODULE__, :turn, [state.turns, mode(), opening(state)]}},
      {4, {:call, __MODULE__, :stop, [state.turns, boolean(), oneof([1, 2]), opening(state)]}},
      {3, {:call, __MODULE__, :release, []}},
      {1, {:call, __MODULE__, :crash_runtime, []}}
    ])
  end

  defp mode, do: oneof(["ask", "code"])

  # How an agent opens the session, if this command starts one: the mode it reports ahead
  # of its answer, how many updates it replays, and whether it answers the load. One that
  # replays nothing either is given up on, which `acp_session_open_test.exs` has.
  defp opening(%{turns: 0}), do: {oneof([nil, mode()]), 0, true}

  defp opening(_state) do
    oneof([
      {oneof([nil, mode()]), integer(0, 3), true},
      {oneof([nil, mode()]), integer(1, 3), false}
    ])
  end

  def precondition(state, {:call, _, command, [n | _] = args}) when command in [:turn, :stop] do
    {_early, _replays, answers?} = List.last(args)
    n == state.turns and (answers? or n > 0)
  end

  def precondition(state, {:call, _, :release, _}), do: state.running
  def precondition(_state, _call), do: true

  def next_state(state, _result, {:call, _, :turn, [_, _, opening]}), do: ran(state, opening)

  def next_state(state, _result, {:call, _, :stop, [_, confirms?, _, opening]}),
    do: %{ran(state, opening) | running: confirms?}

  def next_state(state, _result, _call), do: %{state | running: false}

  defp ran(state, {_early, _replays, answers?}) do
    modes = if state.running, do: state.modes, else: answers?
    %{state | turns: state.turns + 1, running: true, modes: modes}
  end

  def postcondition(state, {:call, _, :turn, [n, mode, opening]}, result) do
    # A load nobody answered says nothing of the session's modes: there is none to pick.
    said = if ran(state, opening).modes, do: result.said == "mode: #{mode}", else: true

    result.status == "completed" and said and opened?(state, result) and
      result.runs == n + 1 and not result.leaked
  end

  def postcondition(state, {:call, _, :stop, [n, confirms?, _, opening]}, result) do
    _ = opening

    result.status == "interrupted" and result.tools == ["interrupted"] and
      result.reports == [if(confirms?, do: "Stopped by user", else: @unconfirmed)] and
      hd(result.stops) == :ok and
      Enum.all?(tl(result.stops), &(&1 in [:ok, {:error, "no running turn"}])) and
      opened?(state, result) and result.runs == n + 1 and not result.leaked
  end

  def postcondition(_state, _call, result), do: result == :ok

  # The processes started, sessions made and sessions loaded for the turn, and how many
  # sessions the prompts so far went to.
  defp opened?(state, result) do
    started = if state.running, do: 0, else: 1
    loaded = if state.turns > 0, do: started, else: 0
    result.opened == {started, started - loaded, loaded} and result.sessions == 1
  end

  # --- commands

  def turn(n, mode, opening) do
    before = agent_log()
    control(opening)
    send_message(n, "say your mode", [%{"id" => "mode", "value" => mode}])
    run = await(&ended_run(&1, n))

    said =
      stream()
      |> StreamState.list("message")
      |> Enum.filter(&(&1["role"] == "assistant" and &1["runId"] == run["id"]))
      |> Enum.map_join(&(&1["text"] || ""))

    Map.merge(seen(before), %{status: run["status"], said: said})
  end

  def stop(n, confirms?, times, opening) do
    before = agent_log()
    control(opening)
    unheard = Path.join(Process.get(:fake_dir), "acme.uncancelled")
    if confirms?, do: File.rm(unheard), else: File.write!(unheard, "")
    wait = if confirms?, do: @wait_ms, else: 20
    Application.put_env(:hal_c2, :acp_cancel_timeout_ms, wait)

    send_message(n, "updates #{JSON.encode!([tool("tool-#{n}")])} then hold", [])
    await(fn state -> Enum.find(tools(state, n), &(&1["status"] == "running")) end)
    stops = for _ <- 1..times, do: interrupt()
    run = await(&ended_run(&1, n))
    if confirms?, do: hear_all()
    state = stream()

    Map.merge(seen(before), %{
      status: run["status"],
      stops: stops,
      tools: Enum.map(tools(state, n), & &1["status"]),
      reports:
        for(
          %{"type" => "run_interrupt_result", "runId" => id, "message" => said} <-
            StreamState.list(state, "turn-item"),
          id == run["id"],
          do: said
        )
    })
  end

  def release, do: Orchestration.release_session(@tid)

  def crash_runtime do
    with [{pid, _}] <- Registry.lookup(HalC2.Acp.Registry, @tid) do
      ref = Process.monitor(pid)
      Process.exit(pid, :kill)

      receive do
        {:DOWN, ^ref, :process, _, _} -> :ok
      after
        @wait_ms -> raise "the runtime did not end"
      end
    end

    :ok
  end

  defp interrupt do
    with {:ok, _} <-
           Orchestration.dispatch(%{"type" => "run.interrupt", "threadId" => @tid}),
         do: :ok
  end

  # The agent answers in order, so what it sent of the stopped turn is with the runtime once
  # this call is answered, and handled once the runtime answers.
  defp hear_all do
    [{runtime, _}] = Registry.lookup(HalC2.Acp.Registry, @tid)
    %{conn: conn} = :sys.get_state(runtime)
    {:ok, _} = Connection.call(conn, "session/list", %{}, @wait_ms)
    _ = :sys.get_state(runtime)
  end

  # Read by the next process of the agent, and the waits by the runtime as it loads.
  defp control({early, replays, answers?}) do
    Application.put_env(:hal_c2, :acp_load_quiet_ms, if(answers?, do: @wait_ms, else: 20))

    early =
      if early,
        do: [%{"sessionUpdate" => "current_mode_update", "currentModeId" => early}],
        else: []

    asked = %{
      "sessionUpdate" => "user_message_chunk",
      "content" => %{"type" => "text", "text" => "replayed question"}
    }

    write_control(%{
      "early" => early,
      "loadReplay" => Enum.take([said("replayed answer"), tool("replayed"), asked], replays),
      "loadAnswers" => answers?
    })
  end

  defp write_control(control) do
    control =
      Map.merge(
        %{
          "legacyModes" => ["ask", "code"],
          "resume" => false,
          "late" => [said("late words"), tool("late")]
        },
        control
      )

    File.write!(
      Path.join(Process.get(:fake_dir), "control.json"),
      JSON.encode!(%{"acme" => control})
    )
  end

  defp said(text) do
    %{
      "sessionUpdate" => "agent_message_chunk",
      "messageId" => text,
      "content" => %{"type" => "text", "text" => text}
    }
  end

  defp tool(id) do
    %{
      "sessionUpdate" => "tool_call",
      "toolCallId" => id,
      "title" => "Search #{id}",
      "kind" => "search",
      "status" => "in_progress"
    }
  end

  defp tools(state, n) do
    state
    |> StreamState.list("turn-item")
    |> Enum.filter(&match?(%{"nativeItemRef" => %{"nativeId" => "tool-" <> _}}, &1))
    |> Enum.filter(&(&1["nativeItemRef"]["nativeId"] == "tool-#{n}"))
  end

  # What the command did with the agent since `before`, and what the thread has.
  defp seen(before) do
    log = agent_log()
    new = Enum.drop(log, length(before))
    count = fn method -> Enum.count(new, &(&1["method"] == method)) end
    prompts = Enum.filter(log, &(&1["method"] == "session/prompt"))
    state = stream()
    shown = inspect([StreamState.list(state, "turn-item"), StreamState.list(state, "message")])

    %{
      opened:
        {Enum.count(new, &(&1["event"] == "launch")), count.("session/new"),
         count.("session/load")},
      sessions: prompts |> Enum.uniq_by(& &1["params"]["sessionId"]) |> length(),
      runs: length(StreamState.list(state, "run")),
      leaked: shown =~ "replayed" or shown =~ "late words" or shown =~ "Search late"
    }
  end

  defp agent_log do
    case File.read(Path.join(Process.get(:fake_dir), "acme.log")) do
      {:ok, text} -> text |> String.split("\n", trim: true) |> Enum.map(&JSON.decode!/1)
      {:error, :enoent} -> []
    end
  end

  defp send_message(n, text, options) do
    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "message.dispatch",
        "threadId" => @tid,
        "messageId" => "m#{n}",
        "text" => text,
        "modelSelection" => %{
          "instanceId" => @instance,
          "model" => "acme/fast",
          "options" => options
        }
      })
  end

  defp ended_run(state, n) do
    state
    |> StreamState.list("run")
    |> Enum.find(
      &(&1["userMessageId"] == "m#{n}" and &1["status"] in ~w(completed failed interrupted))
    )
  end

  defp stream, do: HalC2.Streams.Server.state(HalC2.Streams.ensure(@tid))

  defp await(find) do
    find.(stream()) ||
      receive do
        {:hal_c2_stream, @tid, _} -> await(find)
      after
        @wait_ms -> raise "the turn got no further"
      end
  end

  defp start_case do
    home = HalC2.Prop.scratch_home("acp-sessions")
    Process.put(:fake_dir, home)
    work = Path.join(home, "work")
    File.mkdir_p!(work)

    {_, 0} =
      System.cmd("git", ~w(init -q -b main), cd: work, env: [{"GIT_CONFIG_GLOBAL", "/dev/null"}])

    write_control(%{})

    Application.put_env(:hal_c2, :acp_commands, %{
      @instance => ["python3", "-u", @fake, "--control", home, "--name", "acme"]
    })

    HalC2.Prop.start_services([
      HalC2.Settings,
      {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
      HalC2.Streams,
      HalC2.Shell,
      {Registry, keys: :unique, name: HalC2.Acp.Registry},
      {DynamicSupervisor, name: HalC2.Codex.Supervisor, strategy: :one_for_one}
    ])

    put_registry_agent()
    HalC2.Acp.drop(@instance)

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.create",
        "threadId" => @tid,
        "projectId" => "project-1",
        "title" => "Sessions",
        "modelSelection" => %{"instanceId" => @instance, "model" => "acme/fast"},
        "runtimeMode" => "approval-required",
        "interactionMode" => "default",
        "worktreePath" => work
      })

    :ok = HalC2.Streams.subscribe(@tid, self(), nil)
    # The agent's models are known, so the MC starts none by itself to read them: every
    # process counted is the thread's.
    HalC2.Acp.reload(@instance)
  end

  # The catalog is in memory, so nothing reaches the network.
  defp put_registry_agent do
    binary = %{HalC2.Acp.Catalog.platform() => %{"archive" => "", "cmd" => "./acme"}}

    agent = %{
      "id" => "acme",
      "name" => "acme",
      "version" => "1.0.0",
      "distribution" => %{"binary" => binary}
    }

    HalC2.PersistentTerm.put(
      {HalC2.Acp.Catalog, :index},
      {System.system_time(:millisecond), [agent]}
    )

    {_, version} = HalC2.Settings.get()

    instance = %{
      "driver" => "acpRegistry",
      "enabled" => true,
      "config" => %{"agentId" => "acme"}
    }

    {:ok, _} = HalC2.Settings.put(%{"providerInstances" => %{@instance => instance}}, version)
  end

  defp end_case do
    HalC2.Prop.stop_services()
    HalC2.Acp.drop(@instance)
    :persistent_term.erase({HalC2.Acp.Catalog, :index})

    for key <- [:acp_commands, :acp_cancel_timeout_ms, :acp_load_quiet_ms],
        do: Application.delete_env(:hal_c2, key)
  end
end
