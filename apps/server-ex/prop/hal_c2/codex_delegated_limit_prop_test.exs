defmodule HalC2.CodexDelegatedLimitPropTest do
  @moduledoc """
  A state machine over delegated Codex children (`HalC2.Codex.ThreadRuntime` under
  `HalC2.Orchestration.Delegation`), one after another, each stopping on a usage limit, at
  once or at the deadline of Codex retrying it. Codex may report its windows before the
  turn ends, after it, or never; the reset the MC then asks for may come, come empty, fail,
  take too long, or go with the app-server; and the user may stop the child meanwhile.

  The promise: the child's caller hears of the task once. While the reset may still come it
  hears nothing; once Codex names one the task waits for it, and is reported as the resumed
  run ends; with none it is reported failed, and nothing that comes later, not even right
  behind that end, resumes the child.

  Turns run on the fake app-server in `test/support/fake_codex.py`, which never answers the
  limits read here; the test plays Codex's side of it.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.{Orchestration, StreamState}
  alias HalC2.Orchestration.{Delegation, Entities, LimitRecovery}

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  @fake_codex Path.expand("../../test/support/fake_codex.py", __DIR__)
  @wait_ms 10_000
  @selection %{"instanceId" => "codex", "model" => "gpt-5.4"}
  @ends [:reset, :empty, :error, :too_late, :too_late_then_reset, :exit, :stop]

  property "a delegated Codex child's limit is reported to its caller once",
    numtests: HalC2.Prop.numtests(25),
    max_size: 14 do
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
    home = HalC2.Prop.scratch_home("codex-delegated-limit")
    work = Path.join(home, "work")
    File.mkdir_p!(work)

    {_, 0} =
      System.cmd("git", ~w(init -q -b main), cd: work, env: [{"GIT_CONFIG_GLOBAL", "/dev/null"}])

    limits = Path.join(home, "limits.json")
    File.write!(limits, JSON.encode!("silence"))
    HalC2.Prop.put_system_env("FAKE_CODEX_LIMITS_FILE", limits)
    HalC2.Prop.put_env(:codex_command, ["python3", "-u", @fake_codex])
    # Only a command ends the wait, never the time it takes.
    HalC2.Prop.put_env(:codex_reset_answer_ms, 600_000)

    registries =
      for name <- [HalC2.Codex, HalC2.Claude, HalC2.Acp, HalC2.Pi] do
        registry = Module.concat(name, Registry)
        Supervisor.child_spec({Registry, keys: :unique, name: registry}, id: registry)
      end

    HalC2.Prop.start_services(
      [
        {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
        HalC2.Streams,
        HalC2.Shell,
        Orchestration.TurnWatch,
        HalC2.Mcp,
        HalC2.Settings,
        Supervisor.child_spec({Registry, keys: :duplicate, name: Delegation.Waits},
          id: Delegation.Waits
        )
      ] ++
        registries ++
        [{DynamicSupervisor, name: HalC2.Codex.Supervisor, strategy: :one_for_one}]
    )

    {settings, version} = HalC2.Settings.get()
    on = Map.put(settings, "autoResumeLimitedThreads", true)
    {:ok, _} = HalC2.Settings.put(on, version)
    Process.put(:work, work)
  end

  # --- model ---------------------------------------------------------------------

  # n: the latest child; phase: nil before one, then `:running`, `:asked` (its turn
  # stopped, the reset still to come), `:waiting` (for the reset), `:failed` or `:done` as
  # its caller was told; windows: whether Codex reported a used-up window to its session.
  def initial_state, do: %{n: 0, phase: nil, windows: false}

  def command(%{phase: phase} = state) when phase in [nil, :failed, :done] do
    delegate = {3, {:call, __MODULE__, :delegate, [state.n + 1]}}
    late = {1, {:call, __MODULE__, :late, [state.n]}}
    frequency(if(phase, do: [delegate, late], else: [delegate]))
  end

  def command(%{phase: :running, n: n}) do
    frequency([
      {1, {:call, __MODULE__, :report, [n, boolean()]}},
      {3, {:call, __MODULE__, :stop_on_limit, [n, oneof([:error, :retry])]}}
    ])
  end

  def command(%{phase: :asked, n: n}) do
    frequency([
      {1, {:call, __MODULE__, :report, [n, boolean()]}},
      {4, {:call, __MODULE__, :end_wait, [n, oneof(@ends)]}}
    ])
  end

  def command(%{phase: :waiting, n: n}) do
    frequency([
      {1, {:call, __MODULE__, :late, [n]}},
      {3, {:call, __MODULE__, :resume, [n]}}
    ])
  end

  def precondition(state, {:call, _, :delegate, [n]}),
    do: state.phase in [nil, :failed, :done] and n == state.n + 1

  def precondition(state, {:call, _, :report, [n, _]}),
    do: state.phase in [:running, :asked] and n == state.n

  def precondition(state, {:call, _, :stop_on_limit, [n, _]}),
    do: state.phase == :running and n == state.n

  def precondition(state, {:call, _, :end_wait, [n, _]}),
    do: state.phase == :asked and n == state.n

  def precondition(state, {:call, _, :late, [n]}),
    do: state.phase in [:waiting, :failed, :done] and n == state.n

  def precondition(state, {:call, _, :resume, [n]}),
    do: state.phase == :waiting and n == state.n

  def next_state(_state, _result, {:call, _, :delegate, [n]}),
    do: %{n: n, phase: :running, windows: false}

  def next_state(state, _result, {:call, _, :report, [_, used_up?]}) do
    windows = state.windows or used_up?
    phase = if state.phase == :asked and windows, do: :waiting, else: state.phase
    %{state | windows: windows, phase: phase}
  end

  def next_state(state, _result, {:call, _, :stop_on_limit, _}),
    do: %{state | phase: if(state.windows, do: :waiting, else: :asked)}

  def next_state(state, _result, {:call, _, :end_wait, [_, ended]}),
    do: %{state | phase: if(ended == :reset, do: :waiting, else: :failed)}

  def next_state(state, _result, {:call, _, :late, _}), do: state
  def next_state(state, _result, {:call, _, :resume, _}), do: %{state | phase: :done}

  def postcondition(state, call, seen) do
    wanted = expected(next_state(state, nil, call).phase)
    if seen != wanted, do: IO.puts("#{inspect(call)} left #{inspect(seen)}")
    seen == wanted
  end

  defp expected(phase) when phase in [:running, :asked],
    do: %{task: "running", told: 0, resumes: false}

  defp expected(:waiting), do: %{task: "running", told: 0, resumes: true}
  defp expected(:failed), do: %{task: "failed", told: 1, resumes: false}
  defp expected(:done), do: %{task: "completed", told: 1, resumes: false}

  # --- commands ------------------------------------------------------------------

  # A caller at work delegates to a new child, whose turn Codex holds open.
  def delegate(n) do
    :ok = HalC2.Streams.subscribe(child(n), self(), nil)
    :ok = HalC2.Streams.subscribe(caller(n), self(), nil)

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "thread.create",
        "threadId" => child(n),
        "projectId" => "project-1",
        "title" => "Child #{n}",
        "modelSelection" => @selection,
        "runtimeMode" => "full-access",
        "interactionMode" => "default",
        "worktreePath" => Process.get(:work)
      })

    at = Entities.now()

    {:ok, _} =
      HalC2.Streams.commit(caller(n), :thread, [
        set("thread", caller(n), %{
          "title" => "Caller #{n}",
          "runtimeMode" => "full-access",
          "interactionMode" => "default",
          "createdAt" => at,
          "updatedAt" => at
        }),
        set("run", "run-#{n}", %{"ordinal" => 1, "status" => "running", "requestedAt" => at}),
        set("subagent", task(n), %{
          "origin" => "app_owned",
          "status" => "running",
          "childThreadId" => child(n),
          "completionWake" => "always",
          "completionDelivery" => %{"state" => "pending", "observedByRunId" => nil},
          "runId" => "run-#{n}",
          "startedAt" => at
        }),
        set("node", task(n), %{"kind" => "subagent", "status" => "running"}),
        set("turn-item", "turn-item:subagent:#{task(n)}", %{
          "nodeId" => task(n),
          "ordinal" => 1,
          "type" => "subagent",
          "status" => "running"
        })
      ])

    lineage = %{"relationshipToParent" => "subagent", "parentThreadId" => caller(n)}

    {:ok, _} =
      HalC2.Streams.commit(child(n), :thread, [
        {"thread", child(n), %{"s" => %{"lineage" => lineage}}}
      ])

    # Arming reads whether the caller was put away from its sidebar row.
    :ok = HalC2.Streams.flush_shell(caller(n))

    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "message.dispatch",
        "threadId" => child(n),
        "messageId" => "m#{n}",
        "text" => "wait for it",
        "attachments" => [],
        "modelSelection" => @selection,
        "dispatchMode" => %{"type" => "start_immediately"}
      })

    await(fn ->
      with [{pid, _}] <- Registry.lookup(HalC2.Codex.Registry, child(n)),
           %{turn: %{native_turn_id: turn}} = runtime when is_binary(turn) <- :sys.get_state(pid) do
        Process.put(:runtime, {pid, runtime.conn, runtime.native_thread_id, turn})
      else
        _ -> nil
      end
    end)

    observed(n)
  end

  # Codex reports its windows, one used up or none.
  def report(n, used_up?) do
    notify("account/rateLimits/updated", limits(if(used_up?, do: 100, else: 40)))
    decided(n)
  end

  # Codex stops the child's turn on a limit, naming no reset with it.
  def stop_on_limit(n, :error) do
    {_pid, _conn, _thread, turn} = Process.get(:runtime)
    limit_error(turn, false)
    notify("turn/completed", %{"turn" => %{"id" => turn, "status" => "failed"}})
    decided(n)
  end

  # Codex retries on the limit until the retry's deadline stops the turn, which the fake
  # app-server then ends.
  def stop_on_limit(n, :retry) do
    {pid, _conn, _thread, turn} = Process.get(:runtime)
    ended = make_ref()
    # With an id: `:sys` takes a hook's state that is a pair for another hook.
    :ok = :sys.install(pid, {ended, &relay_end/3, {self(), ended}})
    limit_error(turn, true)
    settle()

    %{turn: %{retry_window: %{token: token, timer: timer}}} = :sys.get_state(pid)
    Process.cancel_timer(timer)
    send(pid, {:retry_deadline, token})

    receive do
      ^ended -> decided(n)
    after
      @wait_ms -> raise "the turn never ended"
    end
  end

  # The wait for the reset is over, `ended` how.
  def end_wait(n, ended) do
    {pid, conn, _thread, _turn} = Process.get(:runtime)
    %{reset_hold: %{hold: hold}} = :sys.get_state(pid)
    Process.put(:hold, hold)

    case ended do
      :reset ->
        answer({:ok, limits(100)})

      :empty ->
        answer({:ok, limits(40)})

      :error ->
        answer({:error, %{"code" => -32_000, "message" => "unavailable"}})

      :too_late ->
        send(pid, {:reset_unanswered, hold})

      # The answer is in the mailbox before the end that releases the session.
      :too_late_then_reset ->
        :sys.suspend(pid)
        send(pid, {:reset_unanswered, hold})
        answer({:ok, limits(100)})
        :sys.resume(pid)

      :exit ->
        Process.exit(conn, :kill)

      :stop ->
        [run] = StreamState.list(current(child(n)), "run")

        {:ok, _} =
          Orchestration.dispatch(%{
            "type" => "run.interrupt",
            "threadId" => child(n),
            "runId" => run["id"]
          })
    end

    await(fn -> ended?(n) end)
    decided(n)
  end

  # Codex names a reset, in an answer and a report, once nothing waits for one.
  def late(n) do
    answer({:ok, limits(100)})
    notify("account/rateLimits/updated", limits(100))
    settle()
    observed(n)
  end

  # The reset passes: only this child goes on, and Codex finishes its run.
  def resume(n) do
    for k <- 1..n, do: :ok = HalC2.Streams.flush_shell(child(k))
    resumed = LimitRecovery.sweep((reset() + 1) * 1000)
    if Enum.map(resumed, & &1["threadId"]) != [child(n)], do: raise("resumed #{inspect(resumed)}")
    await(fn -> told(n) != [] end)
    observed(n)
  end

  # --- observing -----------------------------------------------------------------

  # Once a run's end is decided: the child is to resume, or its caller was told.
  defp decided(n) do
    settle()
    if ended?(n), do: await(fn -> resumes?(n) or told(n) != [] end)
    observed(n)
  end

  defp observed(n),
    do: %{
      task: StreamState.get(current(caller(n)), "subagent")[task(n)]["status"],
      told: length(told(n)),
      resumes: resumes?(n)
    }

  defp ended?(n),
    do: Enum.all?(StreamState.list(current(child(n)), "run"), &(&1["completedAt"] != nil))

  defp resumes?(n), do: LimitRecovery.resumes_at(current(child(n))) != nil

  defp told(n) do
    for {"message:delegate-result:" <> _, message} <-
          StreamState.get(current(caller(n)), "message"),
        do: message["text"]
  end

  # --- Codex's side --------------------------------------------------------------

  defp answer(reply) do
    {pid, conn, _thread, _turn} = Process.get(:runtime)
    send(pid, {:json_rpc, conn, {:reply, {:limits_read, Process.get(:hold)}, reply}})
  end

  defp limit_error(turn, retry?) do
    notify("error", %{
      "turnId" => turn,
      "willRetry" => retry?,
      "error" => %{"message" => "Limit.", "codexErrorInfo" => "usageLimitExceeded"}
    })
  end

  defp notify(method, params) do
    {pid, conn, thread, _turn} = Process.get(:runtime)
    params = Map.put(params, "threadId", thread)
    send(pid, {:json_rpc, conn, {:notification, method, params}})
  end

  defp settle do
    {pid, _conn, _thread, _turn} = Process.get(:runtime)
    GenServer.call(pid, :settle)
  catch
    # The task's end released the session.
    :exit, _ -> :ok
  end

  defp relay_end({test, ended}, {:in, {:json_rpc, _, {_, "turn/completed", _}}}, _process) do
    send(test, ended)
    :done
  end

  defp relay_end(relay, _event, _process), do: relay

  defp limits(percent) do
    primary = %{"usedPercent" => percent, "windowDurationMins" => 300, "resetsAt" => reset()}
    %{"rateLimits" => %{"limitId" => "codex", "primary" => primary}}
  end

  # One reset for the whole case, so a report repeats what an answer said.
  defp reset do
    Process.get(:reset) ||
      tap(System.system_time(:second) + 7200, &Process.put(:reset, &1))
  end

  defp set(kind, id, fields), do: {kind, id, %{"s" => Map.put(fields, "id", id)}}

  defp child(n), do: "child-#{n}"
  defp caller(n), do: "caller-#{n}"
  defp task(n), do: "task-#{n}"

  defp await(fun, deadline \\ System.monotonic_time(:millisecond) + @wait_ms) do
    fun.() ||
      receive do
        {:hal_c2_stream, _, _} -> await(fun, deadline)
      after
        max(deadline - System.monotonic_time(:millisecond), 0) -> raise "never happened"
      end
  end

  defp current(id), do: HalC2.Streams.Server.state(HalC2.Streams.ensure(id))
end
