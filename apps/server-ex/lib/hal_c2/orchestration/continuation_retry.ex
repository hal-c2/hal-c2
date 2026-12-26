defmodule HalC2.Orchestration.ContinuationRetry do
  @moduledoc """
  Tries a restart's continuation again when it failed before its agent took the prompt
  (upstream #27222): a minute later, and once more three minutes after that.

  The end of the failed run records the wait on the thread (`continuationRetry`, the MC's
  own: no client is sent it) in the same commit, so a restart loses no wait and a caller
  whose task the thread works on never sees it without one. The wait stands only while
  that run is the thread's latest: the next run to start, the retry itself or any other,
  takes it off the thread in the commit that starts it. A stop takes it away too
  (`withdrawn/2`), and a fork or an archive of the thread has none.

  A prompt the provider may have taken is never sent again. Claude, the ACP agents, Pi and
  Muse record the provider turn before they send the prompt, so a run without one never
  sent it. Codex records it once Codex answered, so only its runtime can say that it had
  not asked yet (`unsent: true` on the turn). Any other runtime is not known to say. Each
  marks a start that would only be refused again (`refused/2`).
  """

  use GenServer

  require Logger

  import HalC2.Projection.JS, only: [epoch_ms: 1]

  alias HalC2.Orchestration
  alias HalC2.Orchestration.{Delegation, Entities, Recovery}
  alias HalC2.StreamState

  @interval 30_000
  @delays_ms [60_000, 180_000]

  # The runtimes that record the provider turn (`TurnWriter.started/1`) before the prompt.
  @records_first [
    HalC2.Claude.ThreadRuntime,
    HalC2.Acp.ThreadRuntime,
    HalC2.Pi.ThreadRuntime,
    HalC2.Muse.ThreadRuntime
  ]

  @doc """
  Whether the runtime of `instance` records a turn's start before it sends the prompt, so
  that a run which ended without a start was never sent. Codex's start is recorded once it
  answers, and what a plugin's runtime does is not known.
  """
  def records_first?(instance), do: Orchestration.runtime(instance) in @records_first

  # JSON-RPC's invalid request, method and params, and the Agent Client Protocol's
  # sign-in required.
  @refusals [-32600, -32601, -32602, -32000]

  @doc """
  A runtime's `state` with its turn marked as one whose start trying again cannot help:
  the MC refused it itself (the provider is signed out, say). Its prompt was not sent, so
  the next run is handed its message all the same (`HalC2.Orchestration.Handoff`).
  """
  def refused(state), do: %{state | turn: Map.put(state.turn, :unsent, :refused)}

  @doc "`refused/1`, if the provider answered `reason`: the request is invalid or not allowed."
  def refused(state, %{"code" => code}) when code in @refusals, do: refused(state)
  def refused(state, _reason), do: state

  @doc "Options: `interval`, the longest time between sweeps in ms, or nil for no timer."
  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(opts) do
    interval = Keyword.get(opts, :interval, @interval)
    # Not at once: the boot first finishes the stops the restart cut short.
    if interval, do: Process.send_after(self(), :tick, interval)
    {:ok, %{interval: interval, seen: %{}}}
  end

  @impl true
  def handle_info(:tick, state) do
    now = System.system_time(:millisecond)

    {seen, due} =
      try do
        %{seen: seen, due: due} = sweep(now, state.seen)
        {seen, due}
      catch
        # An MC too slow to answer skips a sweep; the next finds the same work.
        :exit, {:timeout, _} = reason ->
          Logger.warning("continuation retries skipped: #{inspect(reason)}")
          {state.seen, nil}
      end

    wait = if due, do: due |> Kernel.-(now) |> max(1_000) |> min(state.interval)
    Process.send_after(self(), :tick, wait || state.interval)
    {:noreply, %{state | seen: seen}, :hibernate}
  end

  @doc """
  Sends every retry due at `now_ms` that is still wanted, and gives up the others that are
  due. `seen` is the last sweep's: the run of each thread found with no wait, whose stream
  is not read again for it. Returns the threads sent to, `seen` for the next sweep, and
  when the next retry is due (nil for none).
  """
  def sweep(now_ms \\ System.system_time(:millisecond), seen \\ %{}) do
    none = %{sent: [], seen: %{}, due: nil}

    if auto_actions?(),
      do: Enum.reduce(failed_starts(), none, &sweep_thread(&1, &2, now_ms, seen)),
      else: none
  end

  defp failed_starts do
    rows =
      HalC2.Shell.query(
        mc: :local,
        kind: "thread",
        where: %{"lastErrorCode" => "turn_start_failed"}
      )

    for {{_mc, thread_id}, {"thread", row}} <- rows,
        row["status"] == "failed" and row["deletedAt"] == nil and row["movedTo"] == nil and
          row["moving"] == nil,
        do: {thread_id, row["latestRunId"]}
  end

  defp sweep_thread({thread_id, run_id}, swept, now_ms, seen) do
    wait = if seen[thread_id] != run_id, do: pending(HalC2.Streams.state(thread_id))
    due = wait && epoch_ms(wait["dueAt"])

    cond do
      wait == nil -> put_in(swept.seen[thread_id], run_id)
      due != nil and due > now_ms -> %{swept | due: min(due, swept.due || due)}
      deliver(thread_id, wait["runId"]) == :sent -> %{swept | sent: [thread_id | swept.sent]}
      true -> swept
    end
  catch
    # One thread that cannot be read or sent to does not hold up the others; it is still
    # due at the next sweep. A send that got its message in has ended the wait.
    :exit, {:timeout, _} = reason ->
      exit(reason)

    kind, reason ->
      Logger.warning("retrying the continuation of #{thread_id}: #{inspect({kind, reason})}")
      swept
  end

  defp deliver(thread_id, run_id) do
    command = Recovery.retry(thread_id, run_id)

    case command && Orchestration.dispatch(command) do
      {:ok, _} ->
        :sent

      refused ->
        if refused,
          do: Logger.warning("continuation of #{thread_id} not retried: #{inspect(refused)}")

        HalC2.Streams.transact(thread_id, :thread, fn state ->
          {changes, _run} = withdrawn(state, run_id)
          {changes, :ok}
        end)

        given_up(thread_id, run_id)
        :refused
    end
  end

  @doc """
  The wait a run that ends `status` with `failure` leaves on its thread, or nil. It leaves
  one if it was a restart's continuation, its prompt certainly never reached the agent,
  nobody stopped it, trying again may help, and it is not the third in a row to fail so.

  `unsent` is what its runtime says of the prompt: true when it was never sent, `:refused`
  when that start was also refused for good, or nil. `stream` is the thread as the end
  commits on it.
  """
  def wait(stream, ids, "failed", %{"code" => "turn_start_failed"}, at, unsent)
      when unsent != :refused do
    run = StreamState.get(stream, "run")[ids.run]
    thread = StreamState.get(stream, "thread")[ids.thread]
    request = "turn-item:run:#{ids.run}:signal:interrupt-request"

    with %{"userMessageId" => "message:restart-continuation:" <> source} <- run,
         true <- auto_actions?() and is_map(thread),
         true <- unsent == true or records_first?(Entities.instance(ids)),
         nil <- StreamState.get(stream, "turn-item")[request],
         delay when delay != nil <- Enum.at(@delays_ms, failed_before(stream, source)),
         true <- Recovery.goes_on?(stream, thread, Map.put(run, "status", "failed")) do
      minutes = div(delay, 60_000)

      %{
        "runId" => ids.run,
        "dueAt" => at |> epoch_ms() |> Kernel.+(delay) |> iso(),
        "hint" =>
          "HAL-C2 tries again in #{minutes} #{if minutes == 1, do: "minute", else: "minutes"}."
      }
    else
      _ -> nil
    end
  end

  def wait(_stream, _ids, _status, _failure, _at, _unsent), do: nil

  # How many continuations in a row failed to start before the one of run `source`.
  defp failed_before(stream, source) do
    case StreamState.fetch(stream, "run", source) do
      %{"userMessageId" => "message:restart-continuation:" <> earlier} = run ->
        if Recovery.never_began?(run), do: 1 + failed_before(stream, earlier), else: 0

      _ ->
        0
    end
  end

  @doc "`failure` as the thread shows it while `wait` runs: with what happens next."
  def announced(failure, nil), do: failure

  def announced(failure, %{"hint" => hint}),
    do: Map.update!(failure, "message", &"#{&1} #{hint}")

  @doc """
  Whether the thread whose stream is `state` waits to continue again. Its work is not over
  then, though no run of it is active: a task it works on stays open
  (`HalC2.Orchestration.Delegation`), and the page it works for goes on saying so.
  """
  def waiting?(state), do: auto_actions?() and pending(state) != nil

  @doc "Whether the retry of run `run_id` may commit on `state`: nothing ended its wait."
  def due?(state, run_id), do: match?(%{"runId" => ^run_id}, pending(state))

  @doc """
  The changes that give up the retry of run `run_id` (nil: whichever waits), and the run
  it was for, or nil when none waits. The failure stays, without the promise to try again.
  """
  def withdrawn(state, run_id \\ nil) do
    case pending(state) do
      %{"runId" => waiting} = wait when run_id in [nil, waiting] ->
        plain = &String.replace_suffix(&1, " #{wait["hint"]}", "")

        texts =
          for {kind, path} <- [
                {"run", ["failure"]},
                {"turn-item", ["failure", "message"]},
                {"provider-session", ["lastError"]}
              ],
              {id, entity} <- StreamState.get(state, kind),
              kind == "provider-session" or waiting in [id, entity["runId"]],
              text when is_binary(text) <- [said(entity, path)],
              plain.(text) != text,
              do: Orchestration.upsert(state, kind, id, &put_in(&1, path, plain.(text)))

        threads =
          for thread <- StreamState.list(state, "thread"),
              do:
                Orchestration.upsert(
                  state,
                  "thread",
                  thread["id"],
                  &Map.delete(&1, "continuationRetry")
                )

        {Enum.filter(threads ++ texts, &is_tuple/1), waiting}

      _ ->
        {[], nil}
    end
  end

  defp said(entity, ["failure", "message"]) do
    case entity["failure"] do
      %{"message" => message} -> message
      _ -> nil
    end
  end

  defp said(entity, [key]), do: entity[key]

  @doc """
  Tells whoever waited on `thread_id` that its run `run_id` failed for good: the caller of
  the task it works on, and the page.
  """
  def given_up(thread_id, run_id) do
    HalC2.Streams.Tasks.start(fn -> Delegation.report(thread_id, run_id, "failed") end)
    HalC2.Streams.Tasks.start(fn -> HalC2.Space.PageAgent.report(thread_id) end)
    :ok
  end

  defp pending(state) do
    with [%{"continuationRetry" => %{"runId" => run_id} = wait} | _] <-
           StreamState.list(state, "thread"),
         %{"id" => ^run_id, "status" => "failed"} <-
           HalC2.Projection.Shell.latest_run(StreamState.list(state, "run")) do
      wait
    else
      _ -> nil
    end
  end

  # An MC without automatic actions (`HAL_C2_MC_NO_AUTO_ACTIONS`) sends no retry, so it
  # waits for none.
  defp auto_actions?, do: Application.get_env(:hal_c2, :auto_actions, true)

  defp iso(ms), do: ms |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()
end
