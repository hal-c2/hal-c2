defmodule HalC2.Orchestration.Wake do
  @moduledoc """
  Wakes a thread for work a provider finished in the background: a message from the
  agent, queued behind the thread's running turn, whose run tells the provider. The
  provider runtimes call `deliver/3` off their own process, since starting the run calls
  back into them.

  A wake for a thread that was archived or deleted is dropped. One the engine does not
  take is tried again, 100 ms later at first and doubling to at most 5 s between tries
  (apps/server ProviderContinuationService.ts), with the same message id, so a try
  that did land is not sent twice. A wake steered into a run (`dispatchMode`
  `steer_active`) that the engine refuses is tried again queued behind it.
  """

  require Logger

  alias HalC2.{Orchestration, StreamState}
  alias HalC2.Orchestration.{Delegation, Entities}

  @tries 10

  def child_spec(_opts), do: Task.Supervisor.child_spec(name: __MODULE__)

  @doc """
  Sends the wake `message` (`text`, `notification` and the like, merged into the
  `message.dispatch`) to `thread_id` in a task of its own. Its run is on the model of
  the latest run on provider instance `opts[:instance]`, the one that woke, or of the
  latest run when it has none. `opts[:message_id]` is the message's id, which is its
  run's (`turn.ids.message`), so the caller can tell that run apart; a new one by
  default. `opts[:origin_run_ids]` are the runs whose work it answers, oldest first
  (`opts[:origin_run_id]` for one), the latest run when none. In that task,
  `opts[:wanted]` is asked before each try and drops the wake by answering false,
  `opts[:on_sent]` runs once the engine has taken the wake, and `opts[:on_dropped]`
  when no wake will be sent: the thread was put away, it is not wanted any more, or every
  try failed.

  `opts[:follow_up]` is for a provider that does not say what it left running, so a
  subagent's task may have ended before the wake: the wake's run is then a task of its
  caller's too, which hears its result and can cancel it (`Delegation.follow_up/5`).
  """
  def deliver(thread_id, message, opts \\ []) do
    message_id = opts[:message_id] || Entities.new_id("message")

    wake = %{
      thread_id: thread_id,
      message_id: message_id,
      message: message,
      instance: opts[:instance],
      origin_run_ids:
        (opts[:origin_run_ids] || [opts[:origin_run_id]])
        |> Enum.filter(&is_binary/1)
        |> Enum.uniq(),
      wanted: Keyword.get(opts, :wanted, fn -> true end),
      on_sent: Keyword.get(opts, :on_sent, fn -> :ok end),
      on_dropped: Keyword.get(opts, :on_dropped, fn -> :ok end)
    }

    start(fn -> if(opts[:follow_up], do: follow_up(wake), else: send_wake(wake, 0)) end)
  end

  @work_tags %{wake_work: true, DOWN: true}

  @doc """
  Starts `work`, for a tool whose work may outlast its call, in a task of its own and
  answers what `HalC2.Pump` waits for next, up to `wait` ms. `step_work/2` then ends the
  wait with `{:ok, result}`, `{:exit, reason}` when the work crashed, or `:late`: the
  work goes on, and once it ends `late` is called with what the wait would have ended
  with as its last argument, to wake the thread with it (`deliver/3`). Both are
  `{module, function, args}`, so neither the wait nor the work keeps the caller's code
  in use.
  """
  def begin_work(work, late, wait) do
    caller = self()
    ref = make_ref()
    # Whoever claims first decides: the work that its caller answers, the caller that
    # it is late.
    claim = :atomics.new(1, [])

    {:ok, pid} =
      start(fn ->
        answer = caught(work)

        if claim?(claim),
          do: send(caller, {:wake_work, ref, answer}),
          else: hand_on(late, answer)
      end)

    deadline = System.monotonic_time(:millisecond) + wait
    work = %{ref: ref, claim: claim, deadline: deadline, monitor: Process.monitor(pid)}
    {:receive, @work_tags, wait, work}
  end

  @doc "The next step of a wait `begin_work/3` started: `{:done, answer}`, or what to wait for."
  def step_work(%{ref: ref} = work, {:message, {:wake_work, ref, answer}}) do
    Process.demonitor(work.monitor, [:flush])
    {:done, answer}
  end

  def step_work(%{monitor: monitor}, {:message, {:DOWN, monitor, _, _, reason}}),
    do: {:done, {:exit, reason}}

  def step_work(work, {:message, _other}) do
    left = max(work.deadline - System.monotonic_time(:millisecond), 0)
    {:receive, @work_tags, left, work}
  end

  def step_work(work, :timeout) do
    if claim?(work.claim) do
      Process.demonitor(work.monitor, [:flush])
      {:done, :late}
    else
      # It ended just now: its answer is on its way.
      {:receive, @work_tags, :infinity, work}
    end
  end

  defp claim?(claim), do: :atomics.exchange(claim, 1, 1) == 0

  defp hand_on({m, f, args}, answer), do: apply(m, f, args ++ [answer])

  defp caught({m, f, args}) do
    {:ok, apply(m, f, args)}
  catch
    kind, reason -> {:exit, {kind, reason}}
  end

  # Only a test runs without a `Wake`: what it starts then stops with its streams, so that
  # none of it reaches the next test.
  defp start(run) do
    if Process.whereis(__MODULE__),
      do: Task.Supervisor.start_child(__MODULE__, run),
      else: HalC2.Streams.Tasks.start(run)
  end

  @doc "How long to wait before try `attempt + 1`, for the `attempt`th failure (from 0)."
  def retry_delay(attempt), do: min(100 * 2 ** min(attempt, 6), 5_000)

  @doc """
  Returns once every wake on its way has been sent or dropped. For tests, which wait on
  it rather than on time.
  """
  def drain do
    case Process.whereis(__MODULE__) && Task.Supervisor.children(__MODULE__) do
      [_ | _] = pids ->
        for ref <- Enum.map(pids, &Process.monitor/1),
            do: receive(do: ({:DOWN, ^ref, _, _, _} -> :ok))

        # Work that ended late (`begin_work/3`) may have sent a wake of its own.
        drain()

      _none ->
        :ok
    end
  end

  defp follow_up(%{thread_id: id, message_id: message_id, message: message} = wake) do
    if put_away?(HalC2.Streams.state(id), id),
      do: drop(wake, "the thread was put away"),
      else:
        Delegation.follow_up(nil, id, message_id, message["text"], fn -> send_wake(wake, 0) end)
  catch
    # The wake matters more than its task, and a message that did go out is not sent twice.
    kind, reason ->
      HalC2.Git.exit_if_stopped()
      Logger.warning("wake of #{wake.thread_id} is no task: #{inspect({kind, reason})}")
      send_wake(wake, 0)
  end

  defp put_away?(stream, thread_id) do
    thread = StreamState.get(stream, "thread")[thread_id] || %{}
    thread["archivedAt"] != nil or thread["deletedAt"] != nil
  end

  defp drop(wake, why) do
    wake.on_dropped.()
    {:error, :dropped, why}
  end

  # Answers the engine's `{:ok, _}`, or `{:error, :dropped, why}` once it is given up.
  defp send_wake(
         %{thread_id: thread_id, message_id: message_id, instance: instance} = wake,
         attempt
       ) do
    stream = HalC2.Streams.state(thread_id)

    if put_away?(stream, thread_id) do
      drop(wake, "the thread was put away")
    else
      runs = StreamState.list(stream, "run")
      own = Enum.filter(runs, &(get_in(&1, ["modelSelection", "instanceId"]) == instance))

      # Not a held queue's run, which waits with a higher ordinal behind the one that ran.
      latest =
        HalC2.Projection.Shell.latest_run(own) || HalC2.Projection.Shell.latest_run(runs) || %{}

      origin_run_ids =
        case wake.origin_run_ids do
          [] -> Enum.filter([wake.message["originRunId"] || latest["id"]], &is_binary/1)
          ids -> ids
        end

      command =
        Map.merge(
          %{
            "type" => "message.dispatch",
            "commandId" => "command:wake:#{message_id}",
            "threadId" => thread_id,
            "messageId" => message_id,
            "attachments" => [],
            "modelSelection" => latest["modelSelection"],
            "dispatchMode" => %{"type" => "queue_after_active"},
            "createdBy" => "agent",
            "creationSource" => "provider"
          },
          wake.message
        )
        |> with_origin_runs(origin_run_ids)
        |> with_flow_origin(stream, origin_run_ids, thread_id)

      case wake.wanted.() && dispatch(command) do
        false -> drop(wake, "it is not wanted any more")
        {:ok, _} = sent -> tap(sent, fn _ -> wake.on_sent.() end)
        {:error, reason} -> retry(unsteered(wake), attempt, reason)
      end
    end
  catch
    kind, reason ->
      HalC2.Git.exit_if_stopped()
      retry(wake, attempt, {kind, reason})
  end

  # A wake steered into a run that would not take it (the user is stopping it) waits
  # behind it instead.
  defp unsteered(%{message: %{"dispatchMode" => %{"type" => "steer_active"}}} = wake),
    do: put_in(wake.message["dispatchMode"], %{"type" => "queue_after_active"})

  defp unsteered(wake), do: wake

  # `originRunId` names the first run whose work the wake answers, `originRunIds` every
  # one when it answers several (Claude's notices of tasks different runs started).
  defp with_origin_runs(command, []), do: command
  defp with_origin_runs(command, [run_id]), do: Map.put(command, "originRunId", run_id)

  defp with_origin_runs(command, [first | _] = run_ids),
    do: Map.merge(command, %{"originRunId" => first, "originRunIds" => run_ids})

  # A wake carries on its origin runs' work, so its message keeps their flow
  # provenance, every flow among them, as a resumed run's does
  # (`HalC2.Orchestration.dispatch/1`). Flows read it there rather than walking back
  # through every wake before it, a walk they cut short (`HalC2.Flows.run_origin/3`).
  defp with_flow_origin(command, stream, origin_run_ids, thread_id) do
    runs =
      for id <- origin_run_ids, run = StreamState.fetch(stream, "run", id), is_map(run), do: run

    if runs != [] and not Enum.any?(~w(flowId scheduledTaskId fromFlow), &command[&1]) do
      runs
      |> Enum.reduce({[], false}, fn run, {flow_ids, from_flow?} ->
        {more, more_from_flow?} = HalC2.Flows.run_origin(stream, run, thread_id)
        {Enum.uniq(flow_ids ++ more), from_flow? or more_from_flow?}
      end)
      |> HalC2.Flows.origin_fields()
      |> then(&Map.merge(command, &1))
    else
      command
    end
  end

  defp retry(wake, attempt, reason) do
    if attempt + 1 < @tries do
      Logger.warning("wake of #{wake.thread_id} not taken, trying again: #{inspect(reason)}")
      Process.sleep(pause(attempt))
      send_wake(wake, attempt + 1)
    else
      Logger.warning("wake of #{wake.thread_id} dropped: #{inspect(reason)}")
      drop(wake, inspect(reason))
    end
  end

  # Tests take the wait out: `{module, function, args}`, called with the attempt,
  # returning the milliseconds to wait.
  defp pause(attempt) do
    case Application.get_env(:hal_c2, :wake_pause) do
      {m, f, a} -> apply(m, f, a ++ [attempt])
      nil -> retry_delay(attempt)
    end
  end

  # Tests refuse a try: `{module, function, args}`, called with the command, returning
  # `:ok` to send it or a result to stand in for the engine's.
  defp dispatch(command) do
    case Application.get_env(:hal_c2, :wake_hook) do
      {m, f, a} ->
        with :ok <- apply(m, f, a ++ [command]), do: Orchestration.dispatch(command)

      nil ->
        Orchestration.dispatch(command)
    end
  end
end
