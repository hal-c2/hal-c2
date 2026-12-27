defmodule HalC2.GrokWorkPropTest do
  import HalC2.Test.Shell, only: [sh: 1]

  @moduledoc """
  A state machine over Grok's background commands and monitors
  (`HalC2.Acp.GrokWork`, run by `HalC2.Acp.ThreadRuntime`), whose reports come in any
  order, twice, late, or before what they are about.

  The promise: the thread lists exactly the work that has started and not ended, and
  work that ended is never listed again. A turn whose answer is complete stays open
  exactly while Grok owes it word of work that ended, and then until Grok is quiet; it
  ends once, and a Stop ends it at once with everything Grok ran. Work that ends between
  turns wakes the thread. A turn that has to start Grok anew ends what the one before ran.

  Turns run on the scripted fake in `test/support/fake_acp_scripted.py`, whose prompts
  only a cancel answers and the next one ends. The test plays Grok's messages itself, as the connection would
  deliver them, and says when a wait is over: the runtime's own are an hour.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.{Orchestration, StreamState}

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  @tid "grok-work-thread"
  @script Path.expand("../../test/support/fake_acp_scripted.py", __DIR__)
  @model %{"instanceId" => "grok", "model" => "grok-code-fast-1"}
  @active ~w(preparing starting running waiting)
  @wait_ms 10_000
  @hour 3_600_000
  @modes ~w(full-access approval-required)
  @tasks for n <- 1..3, do: "#{n}f8e2a4c-5b6d-4e7f-8a9b-1c2d3e4f5a6b"

  property "Grok's background work is listed until it ends, and holds a turn only while owed",
    numtests: HalC2.Prop.numtests(25),
    max_size: 30 do
    forall cmds <- more_commands(4, commands(__MODULE__)) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            start_case()
            {history, state, result} = run_commands(__MODULE__, cmds)
            HalC2.Prop.stop_services()
            HalC2.Acp.forget("grok")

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

  # runs: every turn's status, in order; turn: nil, :running, or :held once its answer is
  # complete; work: the status of each task a call or a check listed, by task; ended: how
  # each task Grok said ended did, listed or not; owed: the tasks an open turn waits to
  # hear of, and whether for their `:result` or a `:report` on them; told: the tasks whose
  # result Grok need not fetch any more, as it was told to once, did, or killed them; quiet: whether it ends if Grok says no more; calls: the calls so
  # far; mode: the thread's permissions, which a running Grok cannot change; grok: the
  # mode the last one was started with.
  def initial_state do
    %{runs: [], turn: nil, work: %{}, ended: %{}, owed: %{}, told: [], quiet: false, calls: 0}
    |> Map.merge(%{mode: "full-access", grok: "full-access"})
  end

  def command(state) do
    task = oneof(@tasks)

    grok = [
      {5, call(:start, [task, oneof([:command, :monitor]), state.calls])},
      {3, call(:move, [task, state.calls])},
      {4, call(:check, [task, oneof(["running", "completed", "failed", nil]), state.calls])},
      {2, call(:kill, [task, state.calls])},
      {3, call(:notice, [task, oneof(["completed", "failed"])])},
      {4, call(:told_ended, [task, oneof(["completed", "failed"])])},
      {2, call(:printed, [task])},
      {1, call(:say, [])},
      {1, call(:think, [])}
    ]

    turn =
      case state.turn do
        nil -> [{8, call(:send, [])}, {5, call(:mode, [hd(@modes -- [state.mode])])}]
        :running -> [{4, call(:answer, [])}, {1, call(:stop, [])}]
        :held -> [{3, call(:quiet, [])}, {1, call(:stop, [])}]
      end

    # A reminder that follows another notice of the same end.
    late =
      case Map.keys(state.ended) -- state.told do
        [] -> []
        tasks -> [{12, call(:told_ended, [oneof(tasks), oneof(["completed", "failed"])])}]
      end

    # Nothing has run yet: there is no Grok to say anything.
    if state.runs == [],
      do: call(:send, []),
      else: frequency(late ++ grok ++ turn ++ [{2, waited(task)}, {1, call(:stale_quiet, [])}])
  end

  defp call(name, args), do: {:call, __MODULE__, name, args}
  defp waited(task), do: call(:waited, [task, oneof([:result, :report])])

  def precondition(state, {:call, _, :send, []}), do: state.turn == nil
  def precondition(%{runs: []}, _call), do: false
  def precondition(state, {:call, _, :mode, [_mode]}), do: state.turn == nil
  def precondition(state, {:call, _, :answer, []}), do: state.turn == :running
  def precondition(state, {:call, _, :quiet, []}), do: state.turn == :held
  def precondition(state, {:call, _, :stop, []}), do: state.turn != nil
  def precondition(_state, _call), do: true

  def next_state(state, _result, {:call, _, :send, []}), do: turn(state)

  def next_state(state, _result, {:call, _, :mode, [mode]}), do: %{state | mode: mode}

  # Grok's calls are read in a turn alone.
  def next_state(state, _result, {:call, _, name, args}) when name in [:start, :move] do
    state = %{state | calls: state.calls + 1}
    if state.turn, do: state |> sign() |> started(hd(args)), else: state
  end

  def next_state(state, _result, {:call, _, :check, [task, status, _n]}) do
    state = %{state | calls: state.calls + 1}

    cond do
      state.turn == nil -> state
      status == nil -> sign(state)
      status == "running" -> state |> sign() |> started(task, state.ended[task] == nil)
      true -> state |> finish(task, status) |> told(task) |> paid(task) |> sign()
    end
  end

  def next_state(state, _result, {:call, _, :kill, [task, _n]}) do
    state = %{state | calls: state.calls + 1}

    if state.turn,
      do: state |> finish(task, "cancelled") |> told(task) |> paid(task) |> sign(),
      else: state
  end

  # The first word of an end is one Grok has more to say of.
  def next_state(state, _result, {:call, _, :notice, [task, status]}) do
    owed? = state.turn == :held and state.ended[task] == nil
    state |> owing(task, :report, owed?) |> finish(task, status)
  end

  # The reminder has Grok fetch the result, whatever else said the task ended before.
  def next_state(state, _result, {:call, _, :told_ended, [task, status]}) do
    owed? = state.turn != nil and task not in state.told
    state |> owing(task, :result, owed?) |> told(task) |> finish(task, status)
  end

  def next_state(state, _result, {:call, _, name, _}) when name in [:printed, :think],
    do: sign(state)

  # Text is a report on every task that is owed one, and the result of none.
  def next_state(state, _result, {:call, _, :say, []}) do
    results = for {task, :result} <- state.owed, into: %{}, do: {task, :result}
    sign(%{state | owed: results})
  end

  def next_state(state, _result, {:call, _, :answer, []}),
    do: if(state.owed == %{}, do: over(state, "completed"), else: %{state | turn: :held})

  def next_state(state, _result, {:call, _, :quiet, []}),
    do: if(state.quiet, do: over(state, "completed"), else: state)

  def next_state(state, _result, {:call, _, :waited, [task, what]}) do
    waiting? = state.owed[task] == what
    state = if waiting?, do: paid(state, task), else: state

    if waiting? and state.turn == :held and state.owed == %{},
      do: over(state, "completed"),
      else: state
  end

  def next_state(state, _result, {:call, _, :stop, []}),
    do: state |> over("interrupted") |> cut_off()

  def next_state(state, _result, {:call, _, :stale_quiet, []}), do: state

  # A turn in another mode starts Grok anew, and what the one before ran ends with it.
  defp turn(state) do
    state = if state.mode == state.grok, do: state, else: cut_off(state)
    runs = state.runs ++ ["running"]
    %{state | runs: runs, turn: :running, owed: %{}, quiet: false, grok: state.mode}
  end

  defp cut_off(state) do
    running = for {task, "running"} <- state.work, into: %{}, do: {task, "interrupted"}
    state = %{state | told: state.told ++ Map.keys(running)}
    %{state | work: Map.merge(state.work, running), ended: Map.merge(state.ended, running)}
  end

  defp over(state, status),
    do: %{
      state
      | runs: List.replace_at(state.runs, -1, status),
        turn: nil,
        owed: %{},
        quiet: false
    }

  # Anything Grok does while nothing is owed: the held turn may end once it is quiet.
  defp sign(%{turn: :held, owed: owed} = state) when owed == %{}, do: %{state | quiet: true}
  defp sign(state), do: state

  defp paid(state, task), do: %{state | owed: Map.delete(state.owed, task)}

  defp told(state, task), do: %{state | told: [task | state.told]}

  defp owing(state, _task, _what, false), do: state

  defp owing(state, task, what, true),
    do: %{state | owed: Map.put(state.owed, task, what), quiet: false}

  defp started(state, task, list? \\ true)
  defp started(state, _task, false), do: state

  defp started(state, task, true) do
    %{state | work: Map.put_new(state.work, task, state.ended[task] || "running")}
  end

  # The first end counts. One of work the thread lists wakes it, if no turn is open.
  defp finish(state, task, status) do
    if state.ended[task] do
      state
    else
      listed? = is_map_key(state.work, task)
      work = if listed?, do: Map.put(state.work, task, status), else: state.work
      state = %{state | ended: Map.put(state.ended, task, status), work: work}
      if listed? and state.turn == nil, do: turn(state), else: state
    end
  end

  def postcondition(state, {:call, _, _, _} = call, seen) do
    expected = expected(next_state(state, nil, call))

    seen == expected or
      (IO.puts("#{inspect(call)}\n  saw #{inspect(seen)}\n  not #{inspect(expected)}") && false)
  end

  defp expected(state) do
    %{
      runs: state.runs,
      held: state.turn == :held,
      running: for({task, "running"} <- state.work, do: task) |> Enum.sort()
    }
  end

  # --- commands ------------------------------------------------------------------

  def send do
    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "message.dispatch",
        "threadId" => @tid,
        "messageId" => "m#{System.unique_integer([:positive])}",
        "text" => "go on",
        "attachments" => [],
        "modelSelection" => @model,
        "dispatchMode" => %{"type" => "start_immediately"}
      })

    asked()
    observed()
  end

  def mode(mode) do
    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.runtime-mode.set",
        "threadId" => @tid,
        "runtimeMode" => mode
      })

    observed()
  end

  def start(task, :command, n) do
    says([
      tool("call-#{n}", "npm run dev"),
      done("call-#{n}", %{"type" => "BackgroundTaskStarted", "task_id" => task})
    ])

    listed(task, n)
  end

  def start(task, :monitor, n) do
    says([
      tool("call-#{n}", "monitor"),
      done("call-#{n}", %{"type" => "Monitor", "task_id" => task, "persistent" => false})
    ])

    listed(task, n)
  end

  # The call Grok moved to the background is done too, which is not its command's end.
  def move(task, n) do
    says([tool("call-#{n}", "npm run dev")])
    notify("x.ai/task_backgrounded", %{"task_id" => task, "tool_call_id" => "call-#{n}"})
    says([done("call-#{n}", nil)])
    listed(task, n)
  end

  def check(task, status, n) do
    result = %{"task_id" => task, "command" => "npm run dev", "status" => status}
    output = %{"type" => "TaskOutput", "MultiResult" => %{"results" => [result]}}
    asks(n, "get_command_or_subagent_output", task, output)
  end

  def kill(task, n), do: asks(n, "kill_command_or_subagent", task, %{"type" => "KillTask"})

  defp asks(n, title, task, output) do
    call = Map.put(tool("call-#{n}", title), "rawInput", %{"task_ids" => [task]})
    says([call, done("call-#{n}", output)])
    observed()
  end

  def notice(task, status) do
    notify("x.ai/task_completed", %{"task_snapshot" => %{"task_id" => task, "status" => status}})
    observed()
  end

  def told_ended(task, status) do
    how = if status == "completed", do: "cleanly", else: "with an error"
    reminds(~s(Monitor "#{task}" ended #{how}.))
  end

  def printed(task),
    do: reminds(~s(<monitor-event task_id="#{task}">it failed, exited</monitor-event>))

  def say, do: chunk("agent_message_chunk", "Here is more.")
  def think, do: chunk("agent_thought_chunk", "Let me see.")

  def answer do
    {_pid, state} = runtime()

    params = %{"promptId" => state.grok_prompt, "stopReason" => "end_turn"}
    notify("x.ai/session/prompt_complete", nil, params)
    observed()
  end

  def stop do
    {:ok, _} = Orchestration.dispatch(%{"type" => "run.interrupt", "threadId" => @tid})
    await_until(fn -> match?({_pid, %{turn: nil}}, runtime()) or runtime() == nil end)
    observed()
  end

  def waited(task, what), do: over({:waited, task, what})

  def quiet do
    {_pid, state} = runtime()
    over({:quiet, state.grok_work.quiet || 0})
  end

  def stale_quiet, do: over({:quiet, 0})

  defp over(event) do
    with {pid, _state} <- runtime(), do: send(pid, {:grok_wait, event})
    observed()
  end

  # --- what Grok says ----------------------------------------------------------------

  defp tool(id, title),
    do: %{
      "sessionUpdate" => "tool_call",
      "toolCallId" => id,
      "title" => title,
      "kind" => "other",
      "status" => "in_progress",
      "rawInput" => %{}
    }

  defp done(id, output),
    do: %{
      "sessionUpdate" => "tool_call_update",
      "toolCallId" => id,
      "status" => "completed",
      "rawOutput" => output
    }

  defp reminds(text), do: chunk("user_message_chunk", text)

  defp chunk(kind, text) do
    says([%{"sessionUpdate" => kind, "content" => %{"type" => "text", "text" => text}}])
    observed()
  end

  defp says(updates), do: for(update <- updates, do: notify("session/update", update))

  # A message of the last Grok that ran, even when a Stop has ended it since.
  defp notify(method, update, params \\ %{}) do
    {conn, session} = Process.get(:grok)
    params = Map.put(params, "sessionId", session)
    params = if update, do: Map.put(params, "update", update), else: params

    with {pid, _state} <- runtime(),
         do: send(pid, {:json_rpc, conn, {:notification, method, params}})
  end

  # --- the real side ---------------------------------------------------------------

  # The new turn's prompt is out. Its waits are an hour, and its Grok the one that talks.
  defp asked do
    await_until(fn -> match?({_pid, %{turn: %{}, grok_prompt: id}} when id != nil, runtime()) end)

    with {pid, %{turn: %{}} = state} <- runtime() do
      Process.put(:grok, {state.conn, state.session_id})

      :sys.replace_state(pid, fn state ->
        put_in(state.grok_work.ms, Map.new(state.grok_work.ms, fn {wait, _} -> {wait, @hour} end))
      end)
    end
  end

  # What was started, by the call that names it in the thread.
  defp listed(task, n) do
    Process.put({:call, "call-#{n}"}, task)
    observed()
  end

  # The thread as it is once the runtime and the store agree on whether a turn is open:
  # a wake is a turn of its own, started off the runtime's process.
  defp observed do
    with {pid, _} <- runtime(), do: :sys.get_state(pid)
    HalC2.Orchestration.Wake.drain()

    await_until(fn ->
      open? = List.last(runs()) == "running"

      case runtime() do
        {_pid, %{turn: nil}} -> not open?
        {_pid, %{grok_prompt: prompt}} -> open? and prompt != nil
        nil -> not open?
      end
    end)

    with {_pid, %{turn: %{}}} <- runtime(), do: asked()

    %{
      runs: runs(),
      held: match?({_pid, %{grok_work: %{turn: :answered}}}, runtime()),
      running: running()
    }
  end

  defp running do
    stream = stream()

    HalC2.Projection.BackgroundWork.derive(
      latest_run: %{"status" => "completed"},
      runs: [],
      provider_threads: StreamState.list(stream, "provider-thread"),
      turn_items: StreamState.list(stream, "turn-item")
    )
    |> Enum.map(&Process.get({:call, &1["taskId"]}, &1["taskId"]))
    |> Enum.sort()
  end

  defp runtime do
    case Registry.lookup(HalC2.Acp.Registry, @tid) do
      [{pid, _}] -> {pid, :sys.get_state(pid)}
      [] -> nil
    end
  end

  defp stream, do: HalC2.Streams.Server.state(HalC2.Streams.ensure(@tid))

  # Every run's status in order; an active run reads as "running", whatever its phase.
  defp runs do
    stream()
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
    for key <- Process.get_keys(), match?({:call, _}, key), do: Process.delete(key)
    home = HalC2.Prop.scratch_home("grok-work")
    work = Path.join(home, "work")
    File.mkdir_p!(work)

    {_, 0} =
      System.cmd("git", ~w(init -q -b main),
        cd: work,
        env: [{"GIT_CONFIG_GLOBAL", "/dev/null"}]
      )

    {:ok, _} = Application.ensure_all_started(:erlexec)

    fake = Path.join(home, "fake")
    bin = Path.join([fake, "bin", "grok"])
    File.mkdir_p!(Path.dirname(bin))

    config = %{
      "configOptions" => [
        %{
          "id" => "model",
          "name" => "Model",
          "type" => "select",
          "currentValue" => "grok-code-fast-1",
          "options" => [%{"value" => "grok-code-fast-1", "name" => "Grok Code Fast"}]
        }
      ],
      "turns" => [%{"match" => "", "steps" => [%{"waitCancel" => true, "orPrompt" => true}]}]
    }

    File.write!(Path.join(fake, "config.json"), JSON.encode!(config))

    File.write!(bin, """
    #!/bin/sh
    export FAKE_DIR=#{sh(fake)} FAKE_BIN="$0"
    exec python3 -u #{sh(@script)} "$@"
    """)

    File.chmod!(bin, 0o755)

    HalC2.Prop.start_services([
      {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
      HalC2.Streams,
      HalC2.Shell,
      HalC2.Orchestration.TurnWatch,
      HalC2.Orchestration.Wake,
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

    HalC2.Acp.forget("grok")
    {settings, version} = HalC2.Settings.get()

    {:ok, _} =
      HalC2.Settings.put(
        put_in(settings, [Access.key("providers", %{}), Access.key("grok", %{})], %{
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
        "title" => "Grok's work",
        "modelSelection" => @model,
        "runtimeMode" => "full-access",
        "interactionMode" => "default",
        "worktreePath" => work
      })

    :ok = HalC2.Streams.subscribe(@tid, self(), nil)
  end
end
