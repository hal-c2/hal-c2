defmodule HalC2.Orchestration.TurnWatch do
  @moduledoc """
  Which process drives each running turn, so no turn outlives what drives it. The
  process that runs a turn claims it (`TurnWriter.started/1`) until
  `TurnWriter.finish/3`. If it crashes first, whatever the provider or plugin, the
  turn ends as failed from what the thread recorded (`TurnWriter.abandon/4`) and the
  thread's next message starts. A process that stops (`:normal`, `:shutdown`) leaves
  its turn alone: an MC shutting down settles its turns at boot
  (`HalC2.Orchestration.Recovery`), and a stop on a turn nothing drives ends it,
  unless its plugin is being stopped while the MC runs (`stopping/2`): that turn ends
  as failed, as at a crash, saying so. So
  does a process killed while the MC stops, as one stuck in a call to its provider is
  at its shutdown limit: this outlives the runtimes, and a failed run is one boot
  recovery would skip, leaving a steer it cut off pending.

  Before that, a turn's start is with the effects worker, which is watched the same way
  (`starting/2`): a worker that crashes takes the starts waiting and running in it, and
  those turns end as failed, saying so (#4225). A runtime the start had reached may claim
  the turn as that end is on its way. The thread's stream decides between them, as both
  commit there only while the turn has not started: the end first, and the runtime is
  told the run ended (`TurnWriter.commit_active/3`) and drives nothing; the start first,
  and the end changes nothing.

  An end the store could not record (a full disk) waits here, in memory, and is tried
  again until the store takes it, with the time the run failed
  (`unrecorded/3`): a provider runtime hands over the end of a turn whose events it
  could not record (`HalC2.Orchestration.Unrecorded`), and a crash's end is kept the
  same way. Until it is recorded the run reads as running and nothing else ends it,
  and the runtime stays watched: one that goes first took its app-server with it, so
  the work it kept running ends with the run, and a provider turn it could not stop
  reads as interrupted. One that goes while a try runs leaves that try's end short of
  what went with it: the try after ends that too, the run already recorded.
  An MC that stops first loses it: the next boot settles the run
  (`HalC2.Orchestration.Recovery`), with its own time.

  A provider turn a runtime left running past its stop (a Codex left-over turn) is
  watched here too, until its end records (`watch_leftover/2`): an end the store
  refused is tried again here, and a runtime that crashes first ends it as
  interrupted, as its app-server went with it. Its run long over, nothing else would
  end it before the next boot.

  The time a Stop has to be answered is kept here too (`watch_stop/3`): it lasts as long
  as the MC, so a restart of the streams alone does not lose it, and it is gone before
  they are when the MC stops. The next MC watches the Stop again
  (`HalC2.Orchestration.rewatch_stops/1`).

  What it holds outlives a crash of its own (#1370), as the runtimes and the streams go
  on: its state is kept in a table the MC's root heir (`HalC2.Heir`) holds meanwhile, and
  so is each request until it is handled, so one that came while it was down, or that it
  had yet to come to, is handled as it starts again (`restore/2`). Nothing is written to
  disk: an MC that stops is the next boot's to settle.
  """

  use GenServer

  require Logger

  alias HalC2.Orchestration.Effects
  alias HalC2.Orchestration.Entities
  alias HalC2.Orchestration.TurnWriter

  @endings __MODULE__.Endings
  @start_lost %{
    "class" => "unknown",
    "code" => "turn_start_failed",
    "message" =>
      "The turn could not start: its start was lost before the provider got it. " <>
        "Send the message again.",
    "retryable" => true
  }
  # `{:state, state}`, and `{key, request}` for each request not handled yet (`post/1`).
  @kept __MODULE__.Kept

  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc """
  The calling process drives run `run_id` of `thread_id` until `release/1`. Returns
  once the claim is in place, so a stop that sees the run running sees it driven.
  """
  def claim(thread_id, run_id) do
    # The run starts from no end of its own.
    ended(run_id)
    ask({:claim, self(), thread_id, run_id}, :ok)
  end

  @doc """
  The start of run `run_id` of `thread_id` is about to be handed to the effects worker.
  Until a runtime claims the run or `start_answered/1`, a crash of that worker ends it as
  failed. Nothing drives the run meanwhile (`driven?/1`). Without a worker the start runs
  in its caller, and nothing is watched.
  """
  def starting(thread_id, run_id) do
    case Process.whereis(Effects) do
      nil -> :ok
      worker -> ask({:starting, worker, thread_id, run_id}, :ok)
    end
  end

  @doc """
  The effects worker is done with the start of run `run_id`: its crash no longer ends the
  run. A runtime's claim stands.
  """
  def start_answered(run_id), do: tell({:start_answered, run_id})

  @doc """
  The supervisor `sup` stops with the plugin it runs (turned off, restarted,
  replaced, or given up after crashing repeatedly: `HalC2.Plugins.Run.Stopping`)
  while the MC runs: a run a process under it drives fails as it goes,
  saying `failure`, as at a crash. Nothing would end it otherwise, and the turn
  queued behind it would wait for good. Returns once those processes are marked.
  """
  def stopping(sup, failure), do: ask({:stopping, sup, failure}, :ok)

  @doc """
  The processes that drive running turns, as `{run_id, thread_id, pid}`: Force stop
  finds the runtime of a provider plugin's turn here.
  """
  def drivers, do: call(:drivers, [])

  @doc "Run `run_id` ended; its process no longer drives it."
  def release(run_id), do: tell({:release, run_id})

  @doc """
  Whether a live process drives run `run_id`. An MC upgraded in place, where this
  process has not started yet, assumes one does.
  """
  def driven?(run_id), do: call({:driven?, run_id}, true)

  @doc """
  Run `run_id` of `thread_id` failed with an end the store did not record: `at`, when
  it failed, and `failure`, why. `provider_turn` is how its provider turn ended:
  `:pending` while the runtime still drives it to an end (the run is not recorded
  until it says), a status, `"running"` for one the provider did not stop, or nil
  for the run's own status. `ended`, with how it ended, is the work the runtime ended,
  and `leftover`, a left-over provider turn's end it heard, as `{id, status}`
  (`TurnWriter.abandon/5`). Recorded once, as soon as the store takes it.
  """
  def unrecorded(thread_id, run_id, %{at: _, failure: _, provider_turn: _} = ending),
    do: tell({:unrecorded, thread_id, run_id, ending})

  @doc """
  The calling runtime left provider turn `id` of `thread_id` running past its stop.
  Watched until its end records (`leftover_recorded/2`): one the store refused
  (`leftover_ended/3`) is tried here until it records, and a runtime that crashes
  first ends it as interrupted. Returns once it is watched.
  """
  def watch_leftover(thread_id, id), do: ask({:watch_leftover, self(), thread_id, id}, :ok)

  @doc "Left-over provider turn `id` ended `status`, but the store refused it: tried here."
  def leftover_ended(thread_id, id, status),
    do: tell({:leftover_ended, thread_id, id, status})

  @doc "Left-over provider turn `id`'s end recorded: no longer watched."
  def leftover_recorded(thread_id, id), do: tell({:leftover_recorded, thread_id, id})

  @doc """
  Marks the Stop of run `run_id` of `thread_id` unanswered in `after_ms`, if the run is
  still active then (`HalC2.Orchestration.stop_unanswered/2`), trying again until the
  streams take it. `:stopped` when this process is not running, and nothing will.
  """
  def watch_stop(thread_id, run_id, after_ms),
    do: ask({:watch_stop, thread_id, run_id, after_ms}, :stopped)

  @doc """
  The end run `run_id` takes, `{status, failure, at}`: the first one asked for since
  its end last recorded (`ended/1`). An end the store refused partway (the work in a
  subagent's thread ended, the run not) stands, so another end of the run that comes
  before the try after it ends the run as that one did. Kept in a table this process
  owns, so an end never waits behind the watch's own messages; the ends of a run take
  turns (`TurnWriter.abandon/5`). An MC upgraded in place, where this process has not
  started yet, takes `ending`.
  """
  def ending(run_id, {_status, _failure, _at} = ending) do
    if :ets.insert_new(@endings, {run_id, ending}) do
      ending
    else
      case :ets.lookup(@endings, run_id) do
        [{_, kept}] -> kept
        [] -> ending
      end
    end
  rescue
    ArgumentError -> ending
  end

  @doc "Run `run_id`'s end recorded: the next end asked for is its own (`ending/2`)."
  def ended(run_id) do
    :ets.delete(@endings, run_id)
    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc """
  Waits for the next try at recording run `run_id`'s unrecorded end to fail, or for
  it to be recorded: `{:unrecorded, at}` or `{:recorded, at}`, `at` the time the run
  failed. One already failed answers at once. For tests.
  """
  def attempted(run_id, timeout \\ 5_000),
    do: GenServer.call(__MODULE__, {:attempted, run_id}, timeout)

  # A request that changes what the watch holds: kept in its table until it is handled, so
  # a watch that is down, or crashes first, handles it as it starts again. With no table
  # (an MC upgraded in place whose watch has not made it yet, or one with no watch) it is
  # sent bare, and `default` stands for a watch that is not there.
  defp ask(request, default) do
    case post(request) do
      nil -> call(request, default)
      key -> call({:posted, key, request}, :ok)
    end
  end

  defp tell(request) do
    case post(request) do
      nil -> GenServer.cast(__MODULE__, request)
      key -> GenServer.cast(__MODULE__, {:posted, key, request})
    end
  end

  # In the order asked, which `restore/2` keeps.
  defp post(request) do
    key = :erlang.unique_integer([:monotonic])
    :ets.insert(@kept, {key, request})
    key
  rescue
    ArgumentError -> nil
  end

  # The watch answers every call at once (ending a run runs in a task of its own), so a
  # call waits as long as its queue does: one that gave up behind a long queue would read
  # as answered when it was not, a claim as held (#3526). A watch that is not running,
  # as while the MC stops, answers `default`.
  defp call(request, default) do
    GenServer.call(__MODULE__, request, :infinity)
  catch
    :exit, _ -> default
  end

  @impl true
  def init(nil) do
    HalC2.Heir.claim([HalC2.Heir], [@endings, @kept])
    tables()

    {:ok, %{claims: %{}, pending: %{}, waiters: %{}, leftovers: %{}, stopping: %{}, stops: %{}},
     {:continue, :restore}}
  end

  @impl true
  def handle_continue(:restore, state) do
    # Read once: a request posted after this is in the mailbox too, and handled from there.
    posted = Enum.sort(for {key, _} = row when is_integer(key) <- :ets.tab2list(@kept), do: row)
    state = restore(state, posted)
    keep(state)
    for {key, _request} <- posted, do: :ets.delete(@kept, key)
    {:noreply, state}
  end

  @impl true
  def handle_cast({:posted, key, request}, state),
    do: once(key, {:noreply, state}, fn -> handle_cast(request, state) end)

  # A run whose end is held keeps its runtime watched until the end records
  # (`recorded/3`): the try that ends it releases it before its answer is heard, and a
  # runtime that goes in between takes its work with it.
  def handle_cast({:release, run_id}, state) do
    if Map.has_key?(state.pending, run_id),
      do: {:noreply, state},
      else: {:noreply, forget(state, run_id)}
  end

  def handle_cast({:start_answered, run_id}, state) do
    case state.claims do
      %{^run_id => {_, _, _, :start}} -> {:noreply, unwatch(state, run_id)}
      _ -> {:noreply, state}
    end
  end

  def handle_cast({:unrecorded, thread_id, run_id, ending}, state) do
    ending =
      state.pending
      |> Map.get(run_id, %{thread: thread_id, failures: 0, trying: false})
      # The first `at` and `failure` stand; how the provider turn ended comes later.
      |> Map.merge(Map.take(ending, [:provider_turn, :ended, :leftover]))
      |> Map.put_new(:at, ending.at)
      |> Map.put_new(:failure, ending.failure)

    {:noreply, try_record(put_in(state.pending[run_id], ending), run_id)}
  end

  def handle_cast({:leftover_ended, thread_id, id, status}, state) do
    key = {thread_id, id}
    leftover = Map.get(state.leftovers, key, %{ref: nil, failures: 0, trying: false})

    {:noreply,
     try_leftover(put_in(state.leftovers[key], Map.put(leftover, :status, status)), key)}
  end

  def handle_cast({:leftover_recorded, thread_id, id}, state),
    do: {:noreply, forget_leftover(state, {thread_id, id})}

  @impl true
  def handle_call({:posted, key, request}, from, state),
    do: once(key, {:reply, :ok, state}, fn -> handle_call(request, from, state) end)

  # The runtime has the start, so a lost one is not tried again: whether the try on its
  # way ended the run, the runtime's own commit hears.
  def handle_call({:claim, pid, thread_id, run_id}, _from, state) do
    state = state |> unwatch(run_id) |> drop_lost_start(run_id)
    {:reply, :ok, put_in(state.claims[run_id], {Process.monitor(pid), pid, thread_id})}
  end

  def handle_call({:starting, worker, thread_id, run_id}, _from, state) do
    claim = {Process.monitor(worker), worker, thread_id, :start}
    {:reply, :ok, put_in(unwatch(state, run_id).claims[run_id], claim)}
  end

  # A start's worker is no driver: the pattern leaves it out.
  def handle_call(:drivers, _from, state),
    do:
      {:reply, for({run_id, {_, pid, thread_id}} <- state.claims, do: {run_id, thread_id, pid}),
       state}

  # A process that has exited no longer drives its run, though its `:DOWN` may still
  # be queued behind this call. A run whose end waits on the store is driven here.
  def handle_call({:driven?, run_id}, _from, state) do
    case state do
      %{pending: %{^run_id => _}} -> {:reply, true, state}
      %{claims: %{^run_id => {_, pid, _}}} -> {:reply, Process.alive?(pid), state}
      _ -> {:reply, false, state}
    end
  end

  # The claiming processes `sup` spawned, by their parents: asking `sup` for its
  # children would wait on a supervisor that is busy, as one ending its children is.
  # Marks of processes the stop left running go with the next stop.
  def handle_call({:stopping, sup, failure}, _from, state) do
    kept = for {pid, _} = mark <- state.stopping, Process.alive?(pid), into: %{}, do: mark

    marks =
      for {_, {_, pid, _}} <- state.claims, under?(pid, sup), into: kept, do: {pid, failure}

    {:reply, :ok, %{state | stopping: marks}}
  end

  def handle_call({:watch_leftover, pid, thread_id, id}, _from, state) do
    key = {thread_id, id}
    state = forget_leftover(state, key)
    leftover = %{ref: Process.monitor(pid), pid: pid, status: nil, failures: 0, trying: false}
    {:reply, :ok, put_in(state.leftovers[key], leftover)}
  end

  # To this process and not to its name: a timer to a name would reach the next MC in
  # the same VM (hal-c2#3636).
  def handle_call({:watch_stop, thread_id, run_id, after_ms}, _from, state) do
    Process.send_after(self(), {:stop_due, thread_id, run_id, 0}, after_ms)
    due = now() + after_ms

    # The time of a Stop asked again is the first one's.
    {:reply, :ok,
     update_in(state.stops[{thread_id, run_id}], fn
       %{due: first} = stop when first <= due -> stop
       _ -> %{due: due, failures: 0}
     end)}
  end

  def handle_call({:attempted, run_id}, from, state) do
    case state.pending do
      %{^run_id => %{failures: failures, at: at}} when failures > 0 ->
        {:reply, {:unrecorded, at}, state}

      _ ->
        {:noreply, update_in(state.waiters[run_id], &[from | &1 || []])}
    end
  end

  @impl true
  def handle_info({:DOWN, ref, :process, pid, reason}, state) do
    case Enum.find(state.claims, fn {_run_id, claim} -> elem(claim, 0) == ref end) do
      {run_id, {_, _, thread_id, :start}} ->
        state = %{state | claims: Map.delete(state.claims, run_id)}

        if crashed?(reason) and not HalC2.Orchestration.Recovery.stopping?() do
          Logger.warning("run #{run_id} lost its start: #{inspect(reason)}")

          lost = %{
            thread: thread_id,
            failures: 0,
            trying: false,
            at: Entities.now(),
            failure: @start_lost,
            provider_turn: nil,
            unstarted: true
          }

          # An end a runtime handed over already stands.
          pending = Map.put_new(state.pending, run_id, lost)
          {:noreply, try_record(%{state | pending: pending}, run_id)}
        else
          {:noreply, state}
        end

      {run_id, {_, _, thread_id}} ->
        {stopped, stopping} = Map.pop(state.stopping, pid)
        state = %{state | claims: Map.delete(state.claims, run_id), stopping: stopping}

        # A runtime that went after the store failed its turn keeps that failure,
        # whatever it went by; its provider turn went with it, and so did the work
        # it kept running (`lost`). One stopped with its plugin fails it too.
        if (crashed?(reason) or stopped != nil or Map.has_key?(state.pending, run_id)) and
             not HalC2.Orchestration.Recovery.stopping?() do
          Logger.warning("run #{run_id} lost its runtime: #{inspect(reason)}")

          ending =
            Map.get(state.pending, run_id, %{
              thread: thread_id,
              failures: 0,
              trying: false,
              at: Entities.now(),
              failure: stopped || "The provider's session ended unexpectedly."
            })
            |> gone()

          {:noreply, try_record(put_in(state.pending[run_id], ending), run_id)}
        else
          {:noreply, state}
        end

      nil ->
        {:noreply, leftover_down(state, ref, reason)}
    end
  end

  def handle_info({:retry, run_id}, state), do: {:noreply, try_record(state, run_id)}

  def handle_info({:attempted, run_id, result}, state) do
    case {result, state.pending} do
      {:ok, %{^run_id => ending}} ->
        claim = state.claims[run_id]
        ending = if lost?(claim), do: gone(ending), else: ending

        # The runtime went while the try ran, its `:DOWN` heard or not: the work it
        # kept running went with it, which the next try ends, the run recorded.
        if ending[:lost] == true and ending[:tried_lost] != true,
          do:
            {:noreply,
             try_record(put_in(state.pending[run_id], %{ending | trying: false}), run_id)},
          else: {:noreply, recorded(state, run_id, ending)}

      {{:error, error}, %{^run_id => ending}} ->
        failures = ending.failures + 1
        Logger.warning("run #{run_id}'s end is not recorded yet (try #{failures}): #{error}")
        {waiters, state} = pop_in(state.waiters[run_id])
        for from <- waiters || [], do: GenServer.reply(from, {:unrecorded, ending.at})
        Process.send_after(self(), {:retry, run_id}, retry_delay(failures))
        ending = Map.delete(%{ending | failures: failures, trying: false}, :restarts)
        {:noreply, put_in(state.pending[run_id], ending)}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({:retry_leftover, key}, state), do: {:noreply, try_leftover(state, key)}

  def handle_info({:leftover_attempted, key, result}, state) do
    case {result, state.leftovers} do
      {:ok, _} ->
        {:noreply, forget_leftover(state, key)}

      {{:error, error}, %{^key => leftover}} ->
        failures = leftover.failures + 1
        Logger.warning("left-over turn #{elem(key, 1)}'s end is not recorded yet: #{error}")
        Process.send_after(self(), {:retry_leftover, key}, retry_delay(failures))
        leftover = Map.delete(%{leftover | failures: failures, trying: false}, :restarts)
        {:noreply, put_in(state.leftovers[key], leftover)}

      _ ->
        {:noreply, state}
    end
  end

  # Marked off this process, as it writes to the thread. The monitor's tag names the Stop,
  # so one whose try went with the streams is tried again.
  def handle_info({:stop_due, thread_id, run_id, failures}, state) do
    mark = fn -> HalC2.Orchestration.stop_unanswered(thread_id, run_id) end

    case HalC2.Streams.Tasks.start(mark) do
      {:ok, pid} ->
        Process.monitor(pid, tag: {:stop_tried, thread_id, run_id, failures})
        {:noreply, state}

      :stopped ->
        {:noreply, retry_stop(state, thread_id, run_id, failures)}
    end
  end

  def handle_info({{:stop_tried, thread_id, run_id, _}, _ref, :process, _pid, :normal}, state),
    do: {:noreply, %{state | stops: Map.delete(state.stops, {thread_id, run_id})}}

  # A try over before it was monitored (`:noproc`) may have failed: marking twice is safe.
  def handle_info({{:stop_tried, thread_id, run_id, failures}, _ref, :process, _, _}, state),
    do: {:noreply, retry_stop(state, thread_id, run_id, failures)}

  # A table the heir gave back (`init/1`).
  def handle_info({:"ETS-TRANSFER", _table, _heir, _data}, state), do: {:noreply, state}

  # What each message changed is kept as it returns, for a watch started after a crash.
  defoverridable handle_cast: 2, handle_call: 3, handle_info: 2

  @impl true
  def handle_cast(message, state), do: message |> super(state) |> kept(state)
  @impl true
  def handle_call(message, from, state), do: message |> super(from, state) |> kept(state)
  @impl true
  def handle_info(message, state), do: message |> super(state) |> kept(state)

  # An MC upgraded in place carries what its version kept: the claims alone, or no times
  # of Stops, whose timers go on (one the watch crashes before is not marked). Its
  # endings' table names no heir and there is none for the state.
  @impl true
  def code_change(_old, %{claims: _} = state, _extra) do
    state =
      state
      |> Map.delete(:endings)
      |> Map.put_new(:leftovers, %{})
      |> Map.put_new(:stopping, %{})
      |> Map.put_new(:stops, %{})

    tables()
    for heir <- HalC2.Heir.option([HalC2.Heir]), do: :ets.setopts(@endings, heir)
    keep(state)
    {:ok, state}
  end

  def code_change(old, claims, extra),
    do: code_change(old, %{claims: claims, pending: %{}, waiters: %{}}, extra)

  defp under?(pid, sup, depth \\ 16)
  defp under?(_pid, _sup, 0), do: false

  defp under?(pid, sup, depth) do
    case Process.info(pid, :parent) do
      {:parent, ^sup} -> true
      {:parent, parent} when is_pid(parent) -> under?(parent, sup, depth - 1)
      _ -> false
    end
  end

  # Held by the root heir while this process is down; gone with it where none runs.
  defp tables do
    for table <- [@endings, @kept], :ets.whereis(table) == :undefined do
      :ets.new(table, [:named_table, :public, :set] ++ HalC2.Heir.option([HalC2.Heir]))
    end
  end

  # A posted request is handled once: here, or by `restore/2`, which takes it from the
  # table first.
  defp once(key, handled, handle) do
    if :ets.member(@kept, key) do
      result = handle.()
      :ets.delete(@kept, key)
      result
    else
      handled
    end
  end

  # Those waiting on a try (`attempted/2`) wait no more once this process is gone.
  defp keep(state), do: :ets.insert(@kept, {:state, Map.delete(state, :waiters)})

  defp kept(result, before) do
    state = elem(result, tuple_size(result) - 1)
    if state != before, do: keep(state)
    result
  end

  # What a watch that crashed held, taken up again: each runtime is watched, one that went
  # meanwhile heard as gone; each end is tried, and each Stop marked at the time it was
  # due; then the requests it had not handled. An entry that cannot be taken up is dropped,
  # and said so, and one whose tries keep crashing the watch waits longer each time
  # (`:restarts`), so neither runs its supervisor out of restarts.
  defp restore(state, posted) do
    last =
      case :ets.lookup(@kept, :state) do
        [{_, %{} = last}] -> last
        _ -> %{}
      end

    kept =
      for kind <- [:stopping, :claims, :pending, :leftovers, :stops],
          %{} = entries <- [last[kind]],
          entry <- entries,
          do: {kind, entry}

    state = Enum.reduce(kept, state, &taken(&2, &1, fn state -> take(&1, state) end))

    Enum.reduce(posted, state, fn {_key, request} = row, state ->
      taken(state, row, fn state -> handle_posted(request, state) end)
    end)
  end

  defp take({:stopping, {pid, failure}}, state) when is_pid(pid),
    do: put_in(state.stopping[pid], failure)

  defp take({:claims, {run_id, {_ref, pid, thread_id}}}, state),
    do: put_in(state.claims[run_id], {Process.monitor(pid), pid, thread_id})

  defp take({:claims, {run_id, {_ref, pid, thread_id, :start}}}, state),
    do: put_in(state.claims[run_id], {Process.monitor(pid), pid, thread_id, :start})

  defp take({:pending, {run_id, %{thread: _, at: _, failure: _} = ending}}, state) do
    ending = again(ending, {:retry, run_id})
    put_in(state.pending[run_id], Map.delete(ending, :tried_lost))
  end

  defp take({:leftovers, {{_thread_id, _id} = key, %{status: _} = leftover}}, state) do
    ref = if leftover.ref && leftover[:pid], do: Process.monitor(leftover.pid)
    put_in(state.leftovers[key], %{again(leftover, {:retry_leftover, key}) | ref: ref})
  end

  defp take({:stops, {{thread_id, run_id} = key, %{due: due, failures: n} = stop}}, state) do
    Process.send_after(self(), {:stop_due, thread_id, run_id, n}, max(due - now(), 0))
    put_in(state.stops[key], stop)
  end

  # Tried at once, or, while the watch crashed before each answer, after a wait.
  defp again(%{failures: failures} = entry, retry) when is_integer(failures) do
    restarts = entry[:restarts] || 0
    Process.send_after(self(), retry, if(restarts == 0, do: 0, else: retry_delay(restarts)))
    Map.merge(entry, %{trying: false, restarts: restarts + 1})
  end

  # The callers of the requests posted to a watch that crashed have gone on.
  defp handle_posted(request, state) do
    case elem(request, 0) do
      call when call in [:claim, :starting, :stopping, :watch_leftover, :watch_stop] ->
        {:reply, :ok, state} = handle_call(request, nil, state)
        state

      _ ->
        {:noreply, state} = handle_cast(request, state)
        state
    end
  end

  defp taken(state, entry, take) do
    take.(state)
  catch
    kind, reason ->
      Logger.error("the turn watch dropped #{inspect(entry)}: #{Exception.format(kind, reason)}")
      state
  end

  defp now, do: System.monotonic_time(:millisecond)

  defp recorded(state, run_id, ending) do
    {waiters, state} = pop_in(state.waiters[run_id])
    for from <- waiters || [], do: GenServer.reply(from, {:recorded, ending.at})
    forget(%{state | pending: Map.delete(state.pending, run_id)}, run_id)
  end

  # One try at a time, off this process: ending a run writes to the thread and starts
  # the next one. A run whose provider turn has not ended yet waits for it. What the
  # try took of its runtime (`tried_lost`) is kept for when it is answered.
  defp try_record(state, run_id) do
    case state.pending do
      %{^run_id => %{trying: false, provider_turn: provider_turn} = ending}
      when provider_turn != :pending ->
        watch = self()
        claim = state.claims[run_id]
        # A runtime that went before its `:DOWN` reached here went as one that had.
        ending = if lost?(claim), do: gone(ending), else: ending

        Task.start(fn ->
          result =
            try do
              TurnWriter.abandon(ending.thread, run_id, "failed", ending.failure,
                at: ending.at,
                provider_turn: ending.provider_turn,
                ended: ending[:ended],
                lost: ending[:lost],
                leftover: ending[:leftover],
                unstarted: ending[:unstarted] == true
              )

              :ok
            rescue
              error -> {:error, Exception.message(error)}
            catch
              kind, reason -> {:error, Exception.format(kind, reason)}
            end

          send(watch, {:attempted, run_id, result})
        end)

        put_in(
          state.pending[run_id],
          Map.merge(ending, %{trying: true, tried_lost: ending[:lost] == true})
        )

      _ ->
        state
    end
  end

  defp retry_stop(state, thread_id, run_id, failures) do
    failures = failures + 1
    delay = retry_delay(failures)
    Process.send_after(self(), {:stop_due, thread_id, run_id, failures}, delay)
    put_in(state.stops[{thread_id, run_id}], %{due: now() + delay, failures: failures})
  end

  defp retry_delay(failures) do
    base = Application.get_env(:hal_c2, :unrecorded_retry_ms, 1_000)
    min(base * Integer.pow(2, min(failures - 1, 10)), 30_000)
  end

  # A left-over turn whose runtime crashed before its end recorded went with its
  # app-server: interrupted. One whose end the runtime handed over stays until it
  # records; one released or stopped with the MC is the next boot's to settle.
  defp leftover_down(state, ref, reason) do
    case Enum.find(state.leftovers, fn {_key, leftover} -> leftover.ref == ref end) do
      {key, %{status: nil} = leftover} ->
        if crashed?(reason) and not HalC2.Orchestration.Recovery.stopping?() do
          Logger.warning("left-over turn #{elem(key, 1)} lost its runtime: #{inspect(reason)}")
          leftover = %{leftover | ref: nil, status: "interrupted"}
          try_leftover(put_in(state.leftovers[key], leftover), key)
        else
          %{state | leftovers: Map.delete(state.leftovers, key)}
        end

      {key, leftover} ->
        put_in(state.leftovers[key], %{leftover | ref: nil})

      nil ->
        state
    end
  end

  # One try at a time, off this process, as for a run's end.
  defp try_leftover(state, {thread_id, id} = key) do
    case state.leftovers do
      %{^key => %{trying: false, status: status} = leftover} when status != nil ->
        watch = self()

        Task.start(fn ->
          result =
            try do
              TurnWriter.provider_turn_ended(thread_id, id, status)
            rescue
              error -> {:error, Exception.message(error)}
            catch
              kind, reason -> {:error, Exception.format(kind, reason)}
            end

          send(watch, {:leftover_attempted, key, result})
        end)

        put_in(state.leftovers[key], %{leftover | trying: true})

      _ ->
        state
    end
  end

  defp forget_leftover(state, key) do
    {leftover, leftovers} = Map.pop(state.leftovers, key)
    if leftover && leftover.ref, do: Process.demonitor(leftover.ref, [:flush])
    %{state | leftovers: leftovers}
  end

  defp forget(state, run_id) do
    ended(run_id)
    unwatch(state, run_id)
  end

  defp drop_lost_start(state, run_id) do
    case state.pending do
      %{^run_id => %{unstarted: true}} -> %{state | pending: Map.delete(state.pending, run_id)}
      _ -> state
    end
  end

  defp unwatch(state, run_id) do
    {claim, claims} = Map.pop(state.claims, run_id)
    if claim, do: Process.demonitor(elem(claim, 0), [:flush])
    %{state | claims: claims}
  end

  # Whether the runtime that holds `claim` went. A start's worker is none: it had no
  # app-server, and what earlier turns left running goes on.
  defp lost?({_ref, pid, _thread_id}),
    do: not Process.alive?(pid) and not HalC2.Orchestration.Recovery.stopping?()

  defp lost?(_claim), do: false

  # A run whose runtime went: its app-server went too, and the work it kept running.
  defp gone(ending),
    do: ending |> Map.update(:provider_turn, nil, &gone_turn/1) |> Map.put(:lost, true)

  # How a runtime's provider turn reads once the runtime went: as the run, if it had not
  # said; one it could not stop went with its app-server.
  defp gone_turn(:pending), do: nil
  defp gone_turn("running"), do: "interrupted"
  defp gone_turn(provider_turn), do: provider_turn

  defp crashed?(reason),
    do: not (reason in [:normal, :shutdown] or match?({:shutdown, _}, reason))
end
