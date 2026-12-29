defmodule HalC2.Orchestration.Effects do
  @moduledoc """
  The durable side effects of accepted commands: starting, steering,
  interrupting and restarting provider turns, answering a provider's
  requests, detaching its session, rewinding its conversation, capturing
  checkpoints, cleaning up a deleted thread's terminals, devices, attached files and
  scheduled tasks, continuing a thread after an update, and generating thread titles.

  Each effect is recorded before it runs (`effect:` rows in the store's meta
  table) and run by this worker: effects of one thread run in order on their
  lane — the provider lane, and separate ones for work that neither waits for
  nor delays the thread's provider work: its title, an archive's terminals, its
  scheduled tasks, and its devices, whose release can take a while — while other
  threads proceed. A failing effect is tried five times in all, waiting 100ms, then
  doubling, never more than 30s, and is then recorded as failed with its error. A
  stop (`provider-turn.interrupt`) whose try has not
  answered in 30 seconds gives up that try, so a provider that never answers
  a stop holds its thread's lane for a bounded time, not forever: a timed out
  stop has reached nothing that later work waits on. A try knows when it is
  given up (`deadline/0`), so a stop that waits on its runtime answers before
  then rather than being killed with the stop sent (`HalC2.RuntimeStop`). `run_now/5` effects
  answer their caller when they finish, which is how dispatch keeps its
  replies; `enqueue/4` effects run in the background.

  When the server process ends, unfinished work tied to the old provider
  process (a turn start, interrupt, steer or restart, an answer) is cancelled
  rather than run again: the provider it meant is gone. The same goes when this worker
  alone crashes, though the providers go on: whether the work reached one is not known.
  `HalC2.Orchestration.TurnWatch.starting/2` then ends the turns whose start went with
  it, and whoever asked for the rest hears that it failed. Work that is safe to
  repeat runs again from the start. A record that ran to done is deleted;
  failed and cancelled records are kept for diagnosis, newest hundred per
  thread and no older than a week, pruned at boot and dropped with their
  thread.

  An effect whose steps must not run twice notes how far it got (`note/2`), and
  its next try goes on from there. One whose tries run out with such a note is
  unfinished (`unfinished/1`): it is kept, waiting on nothing, until its thread
  is used again or the next boot runs it once more. An effect a boot runs again
  carries `"interrupted"`: nothing but its note tells how far it got.

  Ported from upstream T3 Code's `orchestration-v2/EffectOutbox.ts` and
  `EffectWorker.ts` (see `features/mc/orchestration/commands.feature`).
  Handlers live in `HalC2.Orchestration.execute_effect/3`.
  """

  use GenServer

  alias HalC2.Orchestration.Entities

  @process_bound ~w(provider-turn.start provider-turn.interrupt provider-turn.steer
                    provider-turn.restart runtime-request.respond)
  @replay_safe ~w(provider-runtime.continue provider-session.detach
                  provider-thread.rollback checkpoint.capture terminal.cleanup
                  attachment.cleanup device.cleanup scheduled-tasks.cleanup
                  side-chats.cleanup thread-title.generate)
  @process_ended "Cancelled because the server process ended before the effect completed."
  @max_attempts 5
  @base_delay_ms 100
  @max_delay_ms 30_000
  # How long one try of an effect type may run before it gives up (hal-c2#2430).
  @attempt_limits %{"provider-turn.interrupt" => 30_000}
  # How much of a thread's settled failure history a boot keeps.
  @kept_terminal 100
  @terminal_ttl_ms 7 * 24 * 60 * 60 * 1000

  @type result :: :ok | {:ok, term} | {:error, String.t()} | {:retry, String.t()}

  def child_spec(opts) do
    %{id: __MODULE__, start: {__MODULE__, :start_link, [opts]}, type: :worker}
  end

  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc "Whether an effect type is tied to the provider process that was running when it was recorded."
  def process_bound?(type), do: type in @process_bound

  @doc """
  The wait before try `attempt + 1`: 100ms (`:effect_retry_ms`, for tests) doubling,
  capped at 30s.
  """
  def delay(attempt) do
    base = Application.get_env(:hal_c2, :effect_retry_ms, @base_delay_ms)
    min(base * 2 ** (attempt - 1), @max_delay_ms)
  end

  @doc "How long one try of an effect of `type` may run, in milliseconds; `nil` for no limit."
  def attempt_limit(type), do: attempt_limits()[type]

  # Read as each try starts: tests that wait a try's limit out shorten it with
  # `:effect_attempt_limits` (type => ms), over the defaults.
  defp attempt_limits,
    do: Map.merge(@attempt_limits, Application.get_env(:hal_c2, :effect_attempt_limits, %{}))

  @doc """
  When the try of an effect running in this process is given up, in
  `System.monotonic_time(:millisecond)`; `nil` outside a try with a limit. Work in a try
  that may wait long answers before it (`HalC2.RuntimeStop`): a try given up is killed
  where it stands and tried again.
  """
  @spec deadline :: integer | nil
  def deadline, do: Process.get(:hal_c2_effect_deadline)

  # The worker records effects in the store as it takes them, so its calls wait as
  # long as the store's writes do (hal-c2/hal-c2#644).

  @doc """
  Records an effect on `lane` and runs it in the background, answering its id.
  Without a worker (an MC started without one, as in unit tests) it runs in a
  task, unrecorded.
  """
  @spec enqueue(String.t(), String.t(), map, String.t()) :: {:ok, String.t()}
  def enqueue(thread_id, type, args, lane \\ "provider") do
    record = new_record(thread_id, type, args, lane)

    if Process.whereis(__MODULE__) do
      :ok = GenServer.call(__MODULE__, {:enqueue, record, nil, nil}, :infinity)
      {:ok, record["id"]}
    else
      Task.start(fn -> execute_inline(record, nil, @max_attempts) end)
      {:ok, record["id"]}
    end
  end

  @doc """
  Records an effect and waits for its outcome, the way a dispatch waits for
  the provider work it set going. `payload` is carried in memory only (a
  decided turn, say); the record keeps `args`, which is all a replay after a
  restart can rebuild from. An effect asked for from inside the same lane's
  running effect runs here instead of queueing behind itself.
  """
  @spec run_now(String.t(), String.t(), map, term, String.t()) :: result
  def run_now(thread_id, type, args, payload, lane \\ "provider") do
    record = new_record(thread_id, type, args, lane)

    cond do
      Process.get(:hal_c2_effect_key) == {thread_id, lane} ->
        execute_inline(record, payload, @max_attempts)

      Process.whereis(__MODULE__) ->
        GenServer.call(__MODULE__, {:run_now, record, payload}, :infinity)

      true ->
        execute_inline(record, payload, @max_attempts)
    end
  end

  @doc "Cancels an effect: a waiting one never runs, a running one stops and is not retried."
  @spec cancel(String.t()) :: :ok
  def cancel(effect_id) do
    if Process.whereis(__MODULE__),
      do: GenServer.call(__MODULE__, {:cancel, effect_id}, :infinity),
      else: :ok
  end

  @doc "Cancels a thread's unfinished effects of `type` for `run_id`, if any wait or run."
  @spec cancel_pending(String.t(), String.t(), String.t()) :: :ok
  def cancel_pending(thread_id, type, run_id) do
    if Process.whereis(__MODULE__),
      do: GenServer.call(__MODULE__, {:cancel_matching, thread_id, type, run_id}, :infinity),
      else: :ok
  end

  @doc "Cancels a thread's unfinished effects, except the kinds in `except`."
  @spec cancel_thread(String.t(), [String.t()]) :: :ok
  def cancel_thread(thread_id, except \\ []) do
    if Process.whereis(__MODULE__),
      do: GenServer.call(__MODULE__, {:cancel_thread, thread_id, except}, :infinity),
      else: :ok
  end

  @doc "A thread's recorded effects, oldest first."
  @spec effects(String.t()) :: [map]
  def effects(thread_id) do
    HalC2.Store.path()
    |> HalC2.Store.metas("effect:#{thread_id}:")
    |> Map.values()
    |> Enum.map(&JSON.decode!/1)
    |> Enum.sort_by(&recorded_order/1)
  end

  # The order effects were recorded in. `createdAt` is to the millisecond, and work
  # recorded in one millisecond must still run again in its order after a restart:
  # `order` breaks the tie, rising strictly within a boot.
  defp recorded_order(record), do: {record["createdAt"], record["order"]}

  @doc """
  Notes how far the effect running in this process got, as a JSON-safe map, for its next
  try to find as the record's `"progress"`. Answering `{:error, _}` drops the note.
  """
  @spec note(String.t(), map) :: :ok
  def note(effect_id, progress) do
    Process.put({:hal_c2_effect_progress, effect_id}, progress)

    if Process.whereis(__MODULE__),
      do: GenServer.call(__MODULE__, {:note, effect_id, progress}, :infinity),
      else: :ok
  end

  @doc "A thread's effects that gave up part way, oldest first: failed, with their `\"progress\"`."
  @spec unfinished(String.t()) :: [map]
  def unfinished(thread_id) do
    if Process.whereis(__MODULE__),
      do: GenServer.call(__MODULE__, {:unfinished, thread_id}, :infinity),
      else: []
  end

  @doc "Forgets an effect that gave up part way, once what it left undone is done."
  @spec finished(String.t()) :: :ok
  def finished(effect_id), do: GenServer.call(__MODULE__, {:finished, effect_id}, :infinity)

  @doc "Waits until no effect waits or runs (on `thread_id`, or anywhere): a drain, not a sleep."
  @spec drain(String.t() | nil, timeout) :: :ok | {:error, :timeout}
  def drain(thread_id \\ nil, timeout \\ 10_000) do
    if Process.whereis(__MODULE__) do
      GenServer.call(__MODULE__, {:drain, thread_id}, timeout)
    else
      :ok
    end
  catch
    :exit, {:timeout, _} -> {:error, :timeout}
  end

  defp new_record(thread_id, type, args, lane) do
    at = Entities.now()

    %{
      "id" => Entities.new_id("effect"),
      "threadId" => thread_id,
      "type" => type,
      "lane" => lane,
      "status" => "pending",
      "attempts" => 0,
      "delays" => [],
      "error" => nil,
      "args" => args,
      "createdAt" => at,
      "order" => System.unique_integer([:monotonic]),
      "updatedAt" => at
    }
  end

  defp execute_inline(record, payload, attempts_left) do
    will_retry = attempts_left > 1
    record = Map.update!(record, "attempts", &(&1 + 1))

    case execute(record, payload, will_retry) do
      {:retry, _message} when will_retry ->
        Process.sleep(delay(@max_attempts - attempts_left + 1))

        record
        |> Map.put("progress", Process.delete({:hal_c2_effect_progress, record["id"]}))
        |> execute_inline(payload, attempts_left - 1)

      {:retry, message} ->
        {:error, message}

      other ->
        other
    end
  end

  # Runs one try of an effect. A raise out of a handler is a failure like any
  # other, so a broken effect cannot take the worker down with it.
  defp execute(record, payload, will_retry) do
    hook(:execute, record)
    HalC2.Orchestration.execute_effect(record, payload, will_retry)
  catch
    kind, reason ->
      # A try stopped while git ran ends with its worker, without an answer.
      HalC2.Git.exit_if_stopped()

      {:retry,
       if(is_exception(reason),
         do: Exception.message(reason),
         else: Exception.format(kind, reason)
       )}
  end

  # Tests pause an effect at a stage: `{module, function, args}`, called with
  # the stage and the effect record.
  defp hook(stage, record) do
    case Application.get_env(:hal_c2, :effects_hook) do
      {m, f, a} -> apply(m, f, a ++ [stage, record])
      nil -> :ok
    end
  end

  # The worker's clock: `message` reaches it after `ms`. Tests replace it with
  # `{module, function, args}`, called with `ms` and `message` in the worker, to see
  # what it waits for and to let the time pass at once.
  defp after_ms(ms, message) do
    case Application.get_env(:hal_c2, :effects_timer) do
      {m, f, a} -> apply(m, f, a ++ [ms, message])
      nil -> Process.send_after(self(), message, ms)
    end
  end

  defp persist(record) do
    if Process.whereis(HalC2.Store) do
      HalC2.Store.put_meta(
        "effect:#{record["threadId"]}:#{record["id"]}",
        JSON.encode!(record)
      )
    end

    record
  end

  defp unfinished?(record), do: record["status"] == "failed" and record["progress"] != nil

  defp forget(record),
    do: HalC2.Store.delete_meta("effect:#{record["threadId"]}:#{record["id"]}")

  @doc "Deletes a thread's recorded effects, done or not: its history dies with it."
  @spec drop_thread(String.t()) :: :ok
  def drop_thread(thread_id) do
    if Process.whereis(HalC2.Store) do
      HalC2.Store.path()
      |> HalC2.Store.metas("effect:#{thread_id}:")
      |> Map.keys()
      |> Enum.each(&HalC2.Store.delete_meta/1)
    end

    :ok
  end

  ## Worker

  @impl true
  def init(nil) do
    # Effect processes are linked (see `start_effect/2`), so their exits
    # arrive as messages instead of taking the worker down with them.
    Process.flag(:trap_exit, true)
    {:ok, %{queues: %{}, running: %{}, effects: %{}, drains: []}, {:continue, :sweep}}
  end

  # What a lost server process left behind: work tied to its provider
  # processes is cancelled, work that is safe to repeat runs again, and what
  # finished in an earlier boot has served its purpose.
  @impl true
  def handle_continue(:sweep, state) do
    records =
      if Process.whereis(HalC2.Store) do
        HalC2.Store.path()
        |> HalC2.Store.metas("effect:")
        |> Map.values()
        |> Enum.map(&JSON.decode!/1)
        |> Enum.sort_by(&recorded_order/1)
      else
        []
      end

    {:noreply, records |> prune() |> Enum.reduce(state, &sweep/2)}
  end

  defp sweep(%{"status" => "done"} = record, state) do
    forget(record)
    state
  end

  defp sweep(record, state) do
    left = record["status"] in ["pending", "running"] or unfinished?(record)

    cond do
      left and process_bound?(record["type"]) ->
        persist(%{
          record
          | "status" => "cancelled",
            "error" => @process_ended,
            "updatedAt" => Entities.now()
        })

        state

      left ->
        record = Map.merge(record, %{"status" => "pending", "interrupted" => true})
        enqueue_record(state, persist(record), nil, nil)

      true ->
        state
    end
  end

  @impl true
  def handle_call({:enqueue, record, payload, waiter}, _from, state) do
    persist(record)
    {:reply, :ok, enqueue_record(state, record, payload, waiter)}
  end

  def handle_call({:run_now, record, payload}, from, state) do
    persist(record)
    {:noreply, enqueue_record(state, record, payload, from)}
  end

  def handle_call({:cancel, effect_id}, {caller, _}, state),
    do: {:reply, :ok, cancel_effect(state, effect_id, caller)}

  def handle_call({:cancel_matching, thread_id, type, run_id}, {caller, _}, state) do
    ids =
      for {id, effect} <- state.effects,
          effect.record["threadId"] == thread_id and effect.record["type"] == type and
            effect.record["args"]["runId"] == run_id,
          do: id

    {:reply, :ok, cancel_effects(state, ids, caller)}
  end

  def handle_call({:cancel_thread, thread_id, except}, {caller, _}, state) do
    ids =
      for {id, effect} <- state.effects,
          effect.record["threadId"] == thread_id and effect.record["type"] not in except,
          do: id

    {:reply, :ok, cancel_effects(state, ids, caller)}
  end

  def handle_call({:note, effect_id, progress}, _from, state) do
    case state.effects[effect_id] do
      nil ->
        {:reply, :ok, state}

      effect ->
        record = Map.put(effect.record, "progress", progress)

        # What this worker holds is enough for the next try: a store that cannot take the
        # note must not end the worker, and the note with it.
        try do
          persist(record)
        catch
          :exit, _ -> :ok
        end

        {:reply, :ok, put_in(state.effects[effect_id], %{effect | record: record})}
    end
  end

  def handle_call({:unfinished, thread_id}, _from, state) do
    records =
      for {_id, %{record: %{"threadId" => ^thread_id} = record}} <- state.effects,
          unfinished?(record),
          do: record

    {:reply, Enum.sort_by(records, &recorded_order/1), state}
  end

  def handle_call({:finished, effect_id}, _from, state) do
    with %{record: record} <- state.effects[effect_id], do: forget(record)
    {:reply, :ok, %{state | effects: Map.delete(state.effects, effect_id)}}
  end

  def handle_call({:drain, thread_id}, from, state) do
    if drained?(state, thread_id),
      do: {:reply, :ok, state},
      else: {:noreply, %{state | drains: [{from, thread_id} | state.drains]}}
  end

  @impl true
  # A try's answer, or its time running out, counts only for the try still running:
  # a try that timed out may have answered on its way down.
  def handle_info({:effect_result, effect_id, attempt, result}, state) do
    case state.effects[effect_id] do
      %{pid: pid, record: %{"attempts" => ^attempt}} = effect when pid != nil ->
        {:noreply, settle(state, effect, result)}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({:attempt_timeout, effect_id, attempt}, state) do
    case state.effects[effect_id] do
      %{pid: pid, record: %{"attempts" => ^attempt} = record} = effect when pid != nil ->
        Process.exit(pid, :kill)
        Process.demonitor(effect.ref, [:flush])
        seconds = div(attempt_limit(record["type"]), 1000)
        message = "The effect gave up after #{seconds} seconds without an answer."
        {:noreply, settle(state, %{effect | pid: nil, ref: nil}, {:retry, message})}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({:retry, effect_id}, state) do
    case state.effects[effect_id] do
      nil -> {:noreply, state}
      effect -> {:noreply, start_effect(state, effect)}
    end
  end

  # A running effect's process ended without answering (killed from outside):
  # cancelled ones are already settled; others count as a failed try. The link
  # and the monitor both report it; whichever arrives second finds nothing.
  def handle_info({:DOWN, ref, :process, _pid, _reason}, state),
    do: {:noreply, ended(state, Enum.find(state.effects, fn {_id, e} -> e.ref == ref end))}

  def handle_info({:EXIT, pid, _reason}, state),
    do: {:noreply, ended(state, Enum.find(state.effects, fn {_id, e} -> e.pid == pid end))}

  defp ended(state, nil), do: state

  defp ended(state, {_id, effect}),
    do: settle(state, %{effect | pid: nil, ref: nil}, {:retry, "the effect process ended"})

  # Settled failures are kept for diagnosis, not forever: the newest hundred
  # of a thread and none older than a week.
  defp prune(records) do
    cutoff = System.os_time(:millisecond) - @terminal_ttl_ms

    {terminal, live} =
      Enum.split_with(
        records,
        &(&1["status"] in ["failed", "cancelled"] and not unfinished?(&1))
      )

    kept =
      terminal
      |> Enum.group_by(& &1["threadId"])
      |> Enum.flat_map(fn {_thread, rows} ->
        rows
        |> Enum.sort_by(& &1["updatedAt"], :desc)
        |> Enum.take(@kept_terminal)
        |> Enum.filter(&(updated_ms(&1) >= cutoff))
      end)

    kept_ids = MapSet.new(kept, & &1["id"])

    for record <- terminal,
        not MapSet.member?(kept_ids, record["id"]),
        do: forget(record)

    live ++ kept
  end

  defp updated_ms(%{"updatedAt" => iso}) do
    case DateTime.from_iso8601(to_string(iso || "")) do
      {:ok, at, _} -> DateTime.to_unix(at, :millisecond)
      _ -> 0
    end
  end

  defp enqueue_record(state, record, payload, waiter) do
    key = {record["threadId"], record["lane"]}
    effect = %{record: record, payload: payload, waiter: waiter, pid: nil, ref: nil}
    queue = :queue.in(record["id"], Map.get(state.queues, key, :queue.new()))

    %{state | queues: Map.put(state.queues, key, queue)}
    |> put_in([Access.key(:effects), record["id"]], effect)
    |> pump(key)
  end

  defp pump(state, key) do
    with nil <- state.running[key],
         {{:value, effect_id}, queue} <- :queue.out(Map.get(state.queues, key, :queue.new())),
         %{} = effect <- state.effects[effect_id] do
      %{
        state
        | queues: Map.put(state.queues, key, queue),
          running: Map.put(state.running, key, effect_id)
      }
      |> start_effect(effect)
    else
      _ -> state
    end
  end

  defp start_effect(state, effect) do
    record =
      persist(%{
        effect.record
        | "status" => "running",
          "attempts" => effect.record["attempts"] + 1,
          "updatedAt" => Entities.now()
      })

    will_retry = record["attempts"] < @max_attempts
    worker = self()
    key = {record["threadId"], record["lane"]}
    payload = effect.payload

    # Linked, so an effect dies with its worker instead of outliving a
    # restart that would sweep its record as if it had ended; monitored, so
    # its own end is reported whichever way it goes.
    attempt = record["attempts"]
    limit = attempt_limit(record["type"])
    deadline = limit && System.monotonic_time(:millisecond) + limit

    {pid, ref} =
      :erlang.spawn_opt(
        fn ->
          Process.put(:hal_c2_effect_key, key)
          if deadline, do: Process.put(:hal_c2_effect_deadline, deadline)
          result = execute(record, payload, will_retry)
          send(worker, {:effect_result, record["id"], attempt, result})
        end,
        [:link, :monitor]
      )

    if limit, do: after_ms(limit, {:attempt_timeout, record["id"], attempt})

    effect = %{effect | record: record, pid: pid, ref: ref}
    put_in(state, [Access.key(:effects), record["id"]], effect)
  end

  defp settle(state, effect, result) do
    record = effect.record
    key = {record["threadId"], record["lane"]}
    attempts = record["attempts"]

    case result do
      {:retry, message} when attempts < @max_attempts ->
        wait = delay(record["attempts"])

        record =
          persist(%{
            record
            | "status" => "pending",
              "delays" => record["delays"] ++ [wait],
              "error" => message,
              "updatedAt" => Entities.now()
          })

        after_ms(wait, {:retry, record["id"]})
        if effect.ref, do: Process.demonitor(effect.ref, [:flush])
        effect = %{effect | record: record, pid: nil, ref: nil}
        put_in(state, [Access.key(:effects), record["id"]], effect)

      {:retry, message} ->
        finish(state, effect, key, "failed", {:error, message}, message)

      {:error, message} ->
        effect = %{effect | record: Map.delete(record, "progress")}
        finish(state, effect, key, "failed", {:error, message}, message)

      outcome ->
        finish(state, effect, key, "done", outcome, nil)
    end
  end

  defp finish(state, effect, key, status, reply, error) do
    record = %{
      effect.record
      | "status" => status,
        "error" => error,
        "updatedAt" => Entities.now()
    }

    # A failure stays on record for diagnosis (pruned at boot); what ran to
    # done has served its purpose and its row goes.
    if status == "done", do: forget(record), else: persist(record)

    if effect.ref, do: Process.demonitor(effect.ref, [:flush])
    if effect.waiter, do: GenServer.reply(effect.waiter, reply)

    effects =
      if unfinished?(record),
        do:
          Map.put(state.effects, record["id"], %{
            effect
            | record: record,
              payload: nil,
              waiter: nil,
              pid: nil,
              ref: nil
          }),
        else: Map.delete(state.effects, record["id"])

    %{state | running: Map.delete(state.running, key), effects: effects}
    |> pump(key)
    |> answer_drains()
  end

  # The running ones last: cancelling one starts what waits behind it on its lane, which
  # must not run when it is to be cancelled too.
  defp cancel_effects(state, ids, caller) do
    {running, waiting} = Enum.split_with(ids, &(&1 in Map.values(state.running)))
    Enum.reduce(waiting ++ running, state, &cancel_effect(&2, &1, caller))
  end

  # An effect cancelling itself on its way out (a turn start that gave up and
  # abandoned its run) is not killed for it: its answer is simply dropped.
  defp cancel_effect(state, effect_id, caller) do
    case state.effects[effect_id] do
      nil ->
        state

      effect ->
        record = effect.record
        key = {record["threadId"], record["lane"]}

        if effect.pid != nil and effect.pid != caller, do: Process.exit(effect.pid, :kill)
        if effect.ref, do: Process.demonitor(effect.ref, [:flush])
        if effect.waiter, do: GenServer.reply(effect.waiter, {:error, "cancelled"})

        persist(%{record | "status" => "cancelled", "updatedAt" => Entities.now()})

        queue = :queue.filter(&(&1 != effect_id), Map.get(state.queues, key, :queue.new()))

        state = %{
          state
          | queues: Map.put(state.queues, key, queue),
            running:
              if(state.running[key] == effect_id,
                do: Map.delete(state.running, key),
                else: state.running
              ),
            effects: Map.delete(state.effects, effect_id)
        }

        state |> pump(key) |> answer_drains()
    end
  end

  defp drained?(state, thread_id) do
    not Enum.any?(state.effects, fn {_id, %{record: record}} ->
      thread_id in [nil, record["threadId"]] and not unfinished?(record)
    end)
  end

  defp answer_drains(state) do
    {ready, waiting} =
      Enum.split_with(state.drains, fn {_from, thread_id} -> drained?(state, thread_id) end)

    for {from, _thread_id} <- ready, do: GenServer.reply(from, :ok)
    %{state | drains: waiting}
  end

  @doc false
  def replay_safe_types, do: @replay_safe
end
