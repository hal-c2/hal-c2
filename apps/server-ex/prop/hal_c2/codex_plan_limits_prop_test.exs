defmodule HalC2.CodexPlanLimitsPropTest do
  @moduledoc """
  A state machine over one Codex thread (`HalC2.Codex.ThreadRuntime`) running turn
  after turn: a turn may start subagents that report their own reasoning effort, or
  none, and ends completed, failed, stopped on an ordinary usage limit (at once, or at
  the deadline of Codex retrying it), or stopped on a ChatGPT plan's limit for other
  apps (a personal plan's or a Business workspace's, its code reported in the error's
  details, inside a JSON message, or as ChatGPT's prose); between turns, or between a
  usage stop's error, or Codex's retry of one, and the end of its turn, Codex may report its usage windows.

  The promise: the thread's row carries the latest turn's sharing-limit code as
  `lastErrorCode` (class `usage_limit`, no reset), and no sharing code once a later
  turn ends otherwise. A usage window reported after a sharing stop never gives it a reset,
  while an ordinary usage stop, however it ended, learns its reset from one (hal-c2#2964);
  the row shows the reset its failure carries, and limit recovery arms for it exactly
  when there is one. A reset Codex named before the turn ended is there as the run ends,
  when a delegated task's caller is told (hal-c2#3188). A subagent's thread runs at
  the effort its spawn reported, and at none when it reported none, whatever the
  parent's.

  Turns run on the fake app-server in `test/support/fake_codex.py`, which leaves a
  turn saying "wait" open; the test plays Codex's side of its end.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.{Orchestration, StreamState}

  @moduletag timeout: :infinity
  @moduletag capture_log: true

  @tid "codex-thread"
  @fake_codex Path.expand("../../test/support/fake_codex.py", __DIR__)
  @wait_ms 10_000
  @selection %{
    "instanceId" => "codex",
    "model" => "gpt-5.4",
    "options" => [%{"id" => "reasoningEffort", "value" => "medium"}]
  }
  @personal "subscription_sharing_usage_limit_exceeded"
  @workspace "subscription_sharing_workplace_individual_usage_limit_exceeded"
  @windows_named [:usage_then_windows, :retry_then_windows]
  @ends [
    :completed,
    :failed,
    :usage,
    :usage_then_windows,
    :retry_usage,
    :retry_then_windows,
    :retry_429_text,
    {@personal, :details},
    {@personal, :json},
    {@personal, :prose},
    {@workspace, :details},
    {@workspace, :json}
  ]

  property "a Codex thread shows the plan limit its latest turn stopped on",
    numtests: HalC2.Prop.numtests(30),
    max_size: 16 do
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
    home = HalC2.Prop.scratch_home("codex-plan-limits")
    work = Path.join(home, "work")
    File.mkdir_p!(work)
    {_, 0} = System.cmd("git", ~w(init -q -b main), cd: work)
    HalC2.Prop.put_env(:codex_command, ["python3", "-u", @fake_codex])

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
    :ok = HalC2.Shell.subscribe(self())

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
  end

  # --- model ---------------------------------------------------------------------

  # running: whether a turn is open; spawned: subagents started so far; ended: how
  # the latest turn ended (nil before one did); windows: whether Codex has reported
  # a used-up usage window; reset: whether the latest turn's failure carries a reset.
  def initial_state,
    do: %{running: false, spawned: 0, ended: nil, windows: false, reset: false}

  def command(%{running: false}) do
    frequency([
      {2, {:call, __MODULE__, :turn, []}},
      {2, {:call, __MODULE__, :report_windows, []}}
    ])
  end

  def command(state) do
    frequency([
      {2, {:call, __MODULE__, :spawn, [state.spawned + 1, oneof(["low", "high", nil, ""])]}},
      {3, {:call, __MODULE__, :end_turn, [oneof(@ends)]}}
    ])
  end

  def precondition(state, {:call, _, :turn, []}), do: not state.running
  # Codex reports to the session a turn started.
  def precondition(state, {:call, _, :report_windows, []}),
    do: not state.running and state.ended != nil

  def precondition(state, {:call, _, :spawn, [n, _]}),
    do: state.running and n == state.spawned + 1

  def precondition(state, {:call, _, :end_turn, [_]}), do: state.running

  def next_state(state, _result, {:call, _, :turn, []}),
    do: %{state | running: true, reset: false}

  def next_state(state, _result, {:call, _, :spawn, _}),
    do: %{state | spawned: state.spawned + 1}

  # An ordinary usage stop takes its reset from the windows already reported.
  def next_state(state, _result, {:call, _, :end_turn, [ended]}),
    do: %{
      state
      | running: false,
        ended: ended,
        windows: state.windows or ended in @windows_named,
        reset: usage?(ended) and (state.windows or ended in [:retry_429_text | @windows_named])
    }

  def next_state(state, _result, {:call, _, :report_windows, []}),
    do: %{state | windows: true, reset: state.reset or usage?(state.ended)}

  defp usage?(ended), do: ended in [:usage, :retry_usage, :retry_429_text | @windows_named]

  # The child's thread runs at the effort its spawn reported, or at none.
  def postcondition(_state, {:call, _, :spawn, [_, effort]}, seen),
    do: seen == if(effort in [nil, ""], do: nil, else: effort)

  def postcondition(_state, {:call, _, :turn, []}, seen), do: seen == :ok

  # The run ends with the reset its failure then has.
  def postcondition(state, {:call, _, :end_turn, _} = call, seen) do
    expected = expected(next_state(state, nil, call))
    seen == Map.put(expected, :ended_with_reset, expected.reset)
  end

  def postcondition(state, {:call, _, _, _} = call, seen),
    do: seen == expected(next_state(state, nil, call))

  # The row shows the failure's reset (`shown`), and limit recovery arms for exactly a
  # known reset (`armed`).
  defp expected(state), do: state |> ended() |> Map.merge(%{shown: true, armed: state.reset})

  defp ended(%{ended: {code, _}}),
    do: %{code: code, class: "usage_limit", reset: false, message: message(code)}

  # An ordinary usage stop carries Codex's own code for it.
  # A retry on 429 stopped at its deadline fails as a usage limit with the reset its
  # message words, whatever windows Codex reported.
  defp ended(%{ended: :retry_429_text, reset: reset}),
    do: %{code: "responseStreamDisconnected", class: "usage_limit", reset: reset, message: :any}

  defp ended(%{ended: ended, reset: reset}) when ended in [:usage, :retry_usage | @windows_named],
    do: %{code: "usageLimitExceeded", class: "usage_limit", reset: reset, message: :any}

  defp ended(%{ended: :completed}), do: %{code: nil, class: nil, reset: false, message: nil}

  defp ended(%{ended: :failed}),
    do: %{code: nil, class: nil, reset: false, message: "the turn failed"}

  defp message(code), do: HalC2.Codex.SharingLimit.failure(code)["message"]

  # --- commands ------------------------------------------------------------------

  def turn do
    {:ok, _} =
      Orchestration.dispatch(%{
        "type" => "message.dispatch",
        "threadId" => @tid,
        "messageId" => "m#{System.unique_integer([:positive])}",
        "text" => "wait for it",
        "attachments" => [],
        "modelSelection" => @selection,
        "dispatchMode" => %{"type" => "start_immediately"}
      })

    await_until(
      fn ->
        case runtime() do
          {_, %{turn: %{native_turn_id: turn}}} when is_binary(turn) -> true
          _ -> false
        end
      end,
      "no Codex turn"
    )
  end

  # Codex starts subagent `n`, reporting `effort` for it (none for nil).
  def spawn(n, effort) do
    {_, runtime} = runtime()

    item =
      %{
        "type" => "collabAgentToolCall",
        "id" => "collab-#{n}",
        "tool" => "spawnAgent",
        "prompt" => "task #{n}",
        "senderThreadId" => runtime.native_thread_id,
        "receiverThreadIds" => ["native-child-#{n}"],
        "status" => "inProgress",
        "agentsStates" => %{}
      }
      |> then(&if(effort == nil, do: &1, else: Map.put(&1, "reasoningEffort", effort)))

    notify("item/started", Map.put(context(), "item", item))
    settle_runtime()

    case Enum.find(StreamState.list(current(@tid), "subagent"), &(&1["prompt"] == "task #{n}")) do
      nil ->
        :no_subagent

      %{"childThreadId" => child} ->
        options = current(child) |> StreamState.get("thread") |> get_in([child, "modelSelection"])

        Enum.find_value((options || %{})["options"] || [], fn
          %{"id" => "reasoningEffort", "value" => value} -> value
          _ -> nil
        end)
    end
  end

  def end_turn(ended) do
    {_, runtime} = runtime()
    run = runtime.turn.ids.run
    relay = relay_commits()
    turn = %{"id" => runtime.turn.native_turn_id, "status" => "failed"}

    case ended do
      :completed ->
        notify("turn/completed", %{"turn" => %{turn | "status" => "completed"}})

      :failed ->
        notify("turn/completed", %{
          "turn" => Map.put(turn, "error", %{"message" => "the turn failed"})
        })

      :usage ->
        error(%{
          "message" => "You've hit your usage limit.",
          "codexErrorInfo" => "usageLimitExceeded"
        })

        notify("turn/completed", %{"turn" => turn})

      :usage_then_windows ->
        error(%{
          "message" => "You've hit your usage limit.",
          "codexErrorInfo" => "usageLimitExceeded"
        })

        notify_windows()
        notify("turn/completed", %{"turn" => turn})

      # Codex retries the limit until the retry's deadline stops the turn; the fake
      # app-server ends a stopped turn as interrupted.
      retry when retry in [:retry_usage, :retry_then_windows] ->
        notify(
          "error",
          Map.merge(context(), %{
            "willRetry" => true,
            "error" => %{
              "message" => "Reconnecting... 1/5",
              "codexErrorInfo" => "usageLimitExceeded"
            }
          })
        )

        if retry == :retry_then_windows, do: notify_windows()
        settle_runtime()
        {pid, %{turn: %{retry_window: %{token: token, timer: timer}}}} = runtime()
        Process.cancel_timer(timer)
        send(pid, {:retry_deadline, token})

      :retry_429_text ->
        notify(
          "error",
          Map.merge(context(), %{
            "willRetry" => true,
            "error" => %{
              "message" => "Reconnecting... 1/5",
              "codexErrorInfo" => %{
                "responseStreamDisconnected" => %{"httpStatusCode" => 429}
              },
              "additionalDetails" =>
                "You've hit your usage limit, try again at Nov 11th, 2033 3:37 PM."
            }
          })
        )

        settle_runtime()
        {pid, %{turn: %{retry_window: %{token: token, timer: timer}}}} = runtime()
        Process.cancel_timer(timer)
        send(pid, {:retry_deadline, token})

      {code, :details} ->
        error(%{
          "message" => "Codex could not continue.",
          "codexErrorInfo" => "other",
          "additionalDetails" => code
        })

        notify("turn/completed", %{"turn" => turn})

      {code, :json} ->
        message = JSON.encode!(%{"error" => %{"code" => code, "message" => "limit reached"}})
        notify("turn/completed", %{"turn" => Map.put(turn, "error", %{"message" => message})})

      {_personal, :prose} ->
        error(%{"message" => "The user has reached their Subscription Sharing usage limit."})
        notify("turn/completed", %{"turn" => turn})
    end

    await_until(fn -> match?({_, %{turn: nil}}, runtime()) end, "the turn never ended")
    settle_runtime()
    Map.put(observed(), :ended_with_reset, ended_with_reset?(relay, run))
  end

  # Sends this process each batch of events the thread's stream commits from here on.
  defp relay_commits do
    test = self()

    relay =
      spawn_link(fn ->
        :ok = HalC2.Streams.subscribe(@tid, self(), nil)
        send(test, {:relaying, self()})
        relay(test)
      end)

    receive do
      {:relaying, ^relay} -> relay
    after
      @wait_ms -> raise "the relay never subscribed"
    end
  end

  defp relay(test) do
    receive do
      {:hal_c2_stream, @tid, {:events, events}} -> send(test, {:committed, self(), events})
      _ -> :ok
    end

    relay(test)
  end

  # Whether a failure had its reset by the commit that ended `run`.
  defp ended_with_reset?(relay, run, reset? \\ false) do
    receive do
      {:committed, ^relay, events} ->
        reset? =
          reset? or
            Enum.any?(
              events,
              &match?(%{"s" => %{"failure" => %{"resetAt" => at}}} when is_binary(at), &1.patch)
            )

        if Enum.any?(events, &(&1.kind == "run" and &1.entity == run and ended?(&1.patch))) do
          Process.unlink(relay)
          Process.exit(relay, :kill)
          reset?
        else
          ended_with_reset?(relay, run, reset?)
        end
    after
      @wait_ms -> raise "no commit ended the run"
    end
  end

  defp ended?(patch),
    do: get_in(patch, ["s", "status"]) in ~w(completed failed interrupted cancelled)

  # Codex reports a used-up weekly window resetting in two hours.
  def report_windows do
    notify_windows()
    settle_runtime()
    observed()
  end

  defp notify_windows do
    reset = DateTime.utc_now() |> DateTime.add(2 * 3600, :second) |> DateTime.to_unix()

    notify("account/rateLimits/updated", %{
      "rateLimits" => %{
        "limitId" => "codex",
        "primary" => %{"usedPercent" => 40, "windowDurationMins" => 300},
        "secondary" => %{
          "usedPercent" => 100,
          "windowDurationMins" => 10_080,
          "resetsAt" => reset
        }
      }
    })
  end

  # --- the real side ---------------------------------------------------------------

  defp error(error),
    do: notify("error", Map.merge(context(), %{"willRetry" => false, "error" => error}))

  defp context do
    {_, runtime} = runtime()
    %{"threadId" => runtime.native_thread_id, "turnId" => runtime.turn.native_turn_id}
  end

  # The latest run's failure as the stream holds it (`resetAt` is set there and
  # nowhere else), and the shell row's code, class and message for it.
  defp observed do
    state = current(@tid)
    {_, runtime} = runtime()
    run = state |> StreamState.list("run") |> Enum.find(&(&1["id"] == runtime.last_run))

    failure =
      HalC2.Projection.ThreadError.latest_root_provider_failure(
        run,
        StreamState.list(state, "turn-item")
      )

    reset = (failure || %{})["resetAt"]

    # The row is derived apart from the stream: wait until it shows the run ended, with
    # its failure's reset.
    row =
      await_row(
        &(&1["latestRunId"] == runtime.last_run and &1["latestRunCompletedAt"] != nil and
            &1["usageLimitResetAt"] == reset),
        System.monotonic_time(:millisecond) + @wait_ms
      )

    %{
      code: row["lastErrorCode"],
      class: any_class(row["lastErrorClass"]),
      reset: is_binary(reset),
      message: any_message(row["lastError"], row["lastErrorClass"]),
      shown: row["usageLimitResetAt"] == reset,
      armed:
        HalC2.Orchestration.LimitRecovery.command(row, true, System.system_time(:millisecond)) !=
          nil
    }
  end

  # A failed turn's own class, and an ordinary usage stop's wording, are other
  # features' to pin down; here only whether they say usage limit matters.
  defp any_class("usage_limit"), do: "usage_limit"
  defp any_class(_class), do: nil

  defp any_message(message, "usage_limit") do
    if Enum.any?([@personal, @workspace], &(message(&1) == message)), do: message, else: :any
  end

  defp any_message(message, _class), do: message

  defp await_row(ready?, deadline) do
    row =
      case HalC2.Shell.row(node(), @tid) do
        {_kind, row} -> row
        nil -> %{}
      end

    if ready?.(row) do
      row
    else
      receive do
        {:hal_c2_shell, {:rows, _, _}} -> await_row(ready?, deadline)
      after
        max(deadline - System.monotonic_time(:millisecond), 0) -> row
      end
    end
  end

  defp notify(method, params) do
    {pid, runtime} = runtime()
    send(pid, {:json_rpc, runtime.conn, {:notification, method, params}})
  end

  defp settle_runtime do
    case runtime() do
      {pid, _} -> GenServer.call(pid, :settle)
      nil -> :ok
    end
  end

  defp runtime do
    case Registry.lookup(HalC2.Codex.Registry, @tid) do
      [{pid, _}] -> {pid, :sys.get_state(pid)}
      [] -> nil
    end
  end

  defp await_until(fun, what, deadline \\ nil) do
    deadline = deadline || System.monotonic_time(:millisecond) + @wait_ms

    if fun.() do
      :ok
    else
      receive do
        {:hal_c2_stream, @tid, _} -> await_until(fun, what, deadline)
      after
        max(deadline - System.monotonic_time(:millisecond), 0) -> {:timeout, what}
      end
    end
  end

  defp current(tid), do: HalC2.Streams.Server.state(HalC2.Streams.ensure(tid))
end
