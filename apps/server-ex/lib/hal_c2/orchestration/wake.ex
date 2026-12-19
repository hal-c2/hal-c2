defmodule HalC2.Orchestration.Wake do
  @moduledoc """
  Wakes a thread for work a provider finished in the background: a message from the
  agent, queued behind the thread's running turn, whose run tells the provider. The
  Claude and Codex runtimes call `deliver/3` off their own process, since starting the
  run calls back into them.

  A wake for a thread that was archived or deleted is dropped. One the engine does not
  take is tried again, 100 ms later at first and doubling to at most 5 s between tries
  (apps/server ProviderContinuationService.ts), with the same message id, so a try
  that did land is not sent twice.
  """

  require Logger

  alias HalC2.{Orchestration, StreamState}
  alias HalC2.Orchestration.Entities

  @tries 10

  def child_spec(_opts), do: Task.Supervisor.child_spec(name: __MODULE__)

  @doc """
  Sends the wake `message` (`text`, `notification` and the like, merged into the
  `message.dispatch`) to `thread_id` in a task of its own. Its run is on the model of
  the latest run on provider instance `opts[:instance]`, the one that woke, or of the
  latest run when it has none. `opts[:message_id]` is the message's id, which is its
  run's (`turn.ids.message`), so the caller can tell that run apart; a new one by
  default. `opts[:on_dropped]` runs, in that task, when no wake will be sent: the
  thread was put away, or every try failed.
  """
  def deliver(thread_id, message, opts \\ []) do
    message_id = opts[:message_id] || Entities.new_id("message")

    wake = %{
      thread_id: thread_id,
      message_id: message_id,
      message: message,
      instance: opts[:instance],
      origin_run_id: opts[:origin_run_id],
      on_dropped: Keyword.get(opts, :on_dropped, fn -> :ok end)
    }

    run = fn -> send_wake(wake, 0) end

    if Process.whereis(__MODULE__),
      do: Task.Supervisor.start_child(__MODULE__, run),
      else: Task.start(run)
  end

  @doc "How long to wait before try `attempt + 1`, for the `attempt`th failure (from 0)."
  def retry_delay(attempt), do: min(100 * 2 ** min(attempt, 6), 5_000)

  @doc """
  Returns once every wake on its way has been sent or dropped. For tests, which wait on
  it rather than on time.
  """
  def drain do
    if Process.whereis(__MODULE__) do
      refs =
        for pid <- Task.Supervisor.children(__MODULE__), do: Process.monitor(pid)

      for ref <- refs, do: receive(do: ({:DOWN, ^ref, _, _, _} -> :ok))
    end

    :ok
  end

  defp send_wake(
         %{thread_id: thread_id, message_id: message_id, instance: instance} = wake,
         attempt
       ) do
    stream = HalC2.Streams.state(thread_id)
    thread = StreamState.get(stream, "thread")[thread_id] || %{}

    if thread["archivedAt"] != nil or thread["deletedAt"] != nil do
      wake.on_dropped.()
    else
      runs = StreamState.list(stream, "run")
      own = Enum.filter(runs, &(get_in(&1, ["modelSelection", "instanceId"]) == instance))

      # Not a held queue's run, which waits with a higher ordinal behind the one that ran.
      latest =
        HalC2.Projection.Shell.latest_run(own) || HalC2.Projection.Shell.latest_run(runs) || %{}

      origin_run_id = wake.origin_run_id || wake.message["originRunId"] || latest["id"]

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
        |> then(fn cmd ->
          if is_binary(origin_run_id), do: Map.put(cmd, "originRunId", origin_run_id), else: cmd
        end)
        |> with_flow_origin(stream, origin_run_id, thread_id)

      case dispatch(command) do
        {:ok, _} -> :ok
        {:error, reason} -> retry(wake, attempt, reason)
      end
    end
  catch
    kind, reason -> retry(wake, attempt, {kind, reason})
  end

  # A wake carries on its origin run's work, so its message keeps that run's flow
  # provenance, as a resumed run's does (`HalC2.Orchestration.dispatch/1`). Flows read
  # it there rather than walking back through every wake before it, a walk they cut
  # short (`HalC2.Flows.run_origin/3`).
  defp with_flow_origin(command, stream, origin_run_id, thread_id) do
    run = is_binary(origin_run_id) && StreamState.fetch(stream, "run", origin_run_id)

    if is_map(run) and not Enum.any?(~w(flowId scheduledTaskId fromFlow), &command[&1]) do
      case HalC2.Flows.run_origin(stream, run, thread_id) do
        {origin, true} when is_binary(origin) ->
          Map.merge(command, %{"flowId" => origin, "fromFlow" => true})

        {nil, true} ->
          Map.put(command, "fromFlow", true)

        _ ->
          command
      end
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
      wake.on_dropped.()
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
