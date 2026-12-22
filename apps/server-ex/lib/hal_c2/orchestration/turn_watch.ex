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
  """

  use GenServer

  require Logger

  alias HalC2.Orchestration.Entities
  alias HalC2.Orchestration.TurnWriter

  @endings __MODULE__.Endings

  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc """
  The calling process drives run `run_id` of `thread_id` until `release/1`. Returns
  once the claim is in place, so a stop that sees the run running sees it driven.
  """
  def claim(thread_id, run_id), do: call({:claim, self(), thread_id, run_id}, :ok)

  @doc """
  The supervisor `sup` stops with the plugin it runs (turned off, restarted,
  replaced, or given up after crashing repeatedly: `HalC2.Plugins.Run.Stopping`)
  while the MC runs: a run a process under it drives fails as it goes,
  saying `failure`, as at a crash. Nothing would end it otherwise, and the turn
  queued behind it would wait for good. Returns once those processes are marked.
  """
  def stopping(sup, failure), do: call({:stopping, sup, failure}, :ok)

  @doc """
  The processes that drive running turns, as `{run_id, thread_id, pid}`: Force stop
  finds the runtime of a provider plugin's turn here.
  """
  def drivers, do: call(:drivers, [])

  @doc "Run `run_id` ended; its process no longer drives it."
  def release(run_id), do: GenServer.cast(__MODULE__, {:release, run_id})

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
    do: GenServer.cast(__MODULE__, {:unrecorded, thread_id, run_id, ending})

  @doc """
  The calling runtime left provider turn `id` of `thread_id` running past its stop.
  Watched until its end records (`leftover_recorded/2`): one the store refused
  (`leftover_ended/3`) is tried here until it records, and a runtime that crashes
  first ends it as interrupted. Returns once it is watched.
  """
  def watch_leftover(thread_id, id), do: call({:watch_leftover, self(), thread_id, id}, :ok)

  @doc "Left-over provider turn `id` ended `status`, but the store refused it: tried here."
  def leftover_ended(thread_id, id, status),
    do: GenServer.cast(__MODULE__, {:leftover_ended, thread_id, id, status})

  @doc "Left-over provider turn `id`'s end recorded: no longer watched."
  def leftover_recorded(thread_id, id),
    do: GenServer.cast(__MODULE__, {:leftover_recorded, thread_id, id})

  @doc """
  Marks the Stop of run `run_id` of `thread_id` unanswered in `after_ms`, if the run is
  still active then (`HalC2.Orchestration.stop_unanswered/2`), trying again until the
  streams take it. `:stopped` when this process is not running, and nothing will.
  """
  def watch_stop(thread_id, run_id, after_ms),
    do: call({:watch_stop, thread_id, run_id, after_ms}, :stopped)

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
    endings()
    {:ok, %{claims: %{}, pending: %{}, waiters: %{}, leftovers: %{}, stopping: %{}}}
  end

  @impl true
  # A run whose end is held keeps its runtime watched until the end records
  # (`recorded/3`): the try that ends it releases it before its answer is heard, and a
  # runtime that goes in between takes its work with it.
  def handle_cast({:release, run_id}, state) do
    if Map.has_key?(state.pending, run_id),
      do: {:noreply, state},
      else: {:noreply, forget(state, run_id)}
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
  def handle_call({:claim, pid, thread_id, run_id}, _from, state) do
    state = forget(state, run_id)
    {:reply, :ok, put_in(state.claims[run_id], {Process.monitor(pid), pid, thread_id})}
  end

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
    leftover = %{ref: Process.monitor(pid), status: nil, failures: 0, trying: false}
    {:reply, :ok, put_in(state.leftovers[key], leftover)}
  end

  # To this process and not to its name: a timer to a name would reach the next MC in
  # the same VM (hal-c2#3636).
  def handle_call({:watch_stop, thread_id, run_id, after_ms}, _from, state) do
    Process.send_after(self(), {:stop_due, thread_id, run_id, 0}, after_ms)
    {:reply, :ok, state}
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
    case Enum.find(state.claims, fn {_run_id, {run_ref, _, _}} -> run_ref == ref end) do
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
        ending = if claim && lost?(elem(claim, 1)), do: gone(ending), else: ending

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
        ending = %{ending | failures: failures, trying: false}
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
        {:noreply, put_in(state.leftovers[key], %{leftover | failures: failures, trying: false})}

      _ ->
        {:noreply, state}
    end
  end

  # Marked off this process, as it writes to the thread. The monitor's tag names the Stop,
  # so one whose try went with the streams is tried again.
  def handle_info({:stop_due, thread_id, run_id, failures}, state) do
    mark = fn -> HalC2.Orchestration.stop_unanswered(thread_id, run_id) end

    case HalC2.Streams.Tasks.start(mark) do
      {:ok, pid} -> Process.monitor(pid, tag: {:stop_tried, thread_id, run_id, failures})
      :stopped -> retry_stop(thread_id, run_id, failures)
    end

    {:noreply, state}
  end

  def handle_info({{:stop_tried, _, _, _}, _ref, :process, _pid, :normal}, state),
    do: {:noreply, state}

  # A try over before it was monitored (`:noproc`) may have failed: marking twice is safe.
  def handle_info({{:stop_tried, thread_id, run_id, failures}, _ref, :process, _, _}, state) do
    retry_stop(thread_id, run_id, failures)
    {:noreply, state}
  end

  # An MC upgraded in place carries the claims alone.
  @impl true
  def code_change(_old, %{claims: _} = state, _extra) do
    endings()

    {:ok,
     state
     |> Map.delete(:endings)
     |> Map.put_new(:leftovers, %{})
     |> Map.put_new(:stopping, %{})}
  end

  def code_change(_old, claims, _extra) do
    endings()
    {:ok, %{claims: claims, pending: %{}, waiters: %{}, leftovers: %{}, stopping: %{}}}
  end

  defp under?(pid, sup, depth \\ 16)
  defp under?(_pid, _sup, 0), do: false

  defp under?(pid, sup, depth) do
    case Process.info(pid, :parent) do
      {:parent, ^sup} -> true
      {:parent, parent} when is_pid(parent) -> under?(parent, sup, depth - 1)
      _ -> false
    end
  end

  defp endings do
    if :ets.whereis(@endings) == :undefined,
      do: :ets.new(@endings, [:named_table, :public, :set])
  end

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
        ending = if claim && lost?(elem(claim, 1)), do: gone(ending), else: ending

        Task.start(fn ->
          result =
            try do
              TurnWriter.abandon(ending.thread, run_id, "failed", ending.failure,
                at: ending.at,
                provider_turn: ending.provider_turn,
                ended: ending[:ended],
                lost: ending[:lost],
                leftover: ending[:leftover]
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

  defp retry_stop(thread_id, run_id, failures) do
    failures = failures + 1
    Process.send_after(self(), {:stop_due, thread_id, run_id, failures}, retry_delay(failures))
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

  # A run claimed again, or released once it ended, starts from no end of its own.
  defp forget(state, run_id) do
    {claim, claims} = Map.pop(state.claims, run_id)
    if claim, do: Process.demonitor(elem(claim, 0), [:flush])
    :ets.delete(@endings, run_id)
    %{state | claims: claims}
  end

  defp lost?(pid),
    do: not Process.alive?(pid) and not HalC2.Orchestration.Recovery.stopping?()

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
