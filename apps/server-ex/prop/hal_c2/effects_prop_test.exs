defmodule HalC2.EffectsPropTest do
  @moduledoc """
  The recorded side effects of accepted commands (`HalC2.Orchestration.Effects`):
  a thread's effects run in the order they were recorded on their lane and every
  one settles, and a worker that starts over work a lost server process left
  behind cancels what was tied to its provider processes — with the reason
  recorded, its tries untouched — and runs what is safe to repeat again.

  What an effect notes of how far it got (`Effects.note/2`) is its own: its later
  tries find it, the last note winning, over restarts too, and an effect that gave up
  with one is unfinished until it is finished, cancelled or run again by a boot.

  A worker that crashes alone, the runtimes going on, ends the turns whose start went
  with it (`HalC2.Orchestration.TurnWatch.starting/2`), each once, and no other.
  """

  use ExUnit.Case, async: false
  use PropCheck

  alias HalC2.Orchestration
  alias HalC2.Orchestration.{Effects, Entities, TurnWatch, TurnWriter}
  alias HalC2.StreamState

  @moduletag timeout: :infinity

  @threads ~w(t1 t2)
  @bound ~w(provider-turn.start provider-turn.interrupt provider-turn.steer
            provider-turn.restart runtime-request.respond)
  @safe ~w(provider-runtime.continue provider-session.detach provider-thread.rollback
           checkpoint.capture terminal.cleanup attachment.cleanup device.cleanup scheduled-tasks.cleanup
           thread-title.generate)
  @process_ended "Cancelled because the server process ended before the effect completed."

  # The effects hook: what ran, in the order it ran.
  def note(test, :execute, record), do: send(test, {:executed, record["id"]})

  property "effects run in lane order and settle", numtests: HalC2.Prop.numtests(25) do
    forall work <-
             list(
               {oneof(Enum.map(@threads, &exactly/1)),
                oneof([
                  exactly("terminal.cleanup"),
                  exactly("checkpoint.capture"),
                  exactly("unknown.kind")
                ])}
             ) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            home = services()
            Application.put_env(:hal_c2, :effects_hook, {__MODULE__, :note, [self()]})

            enqueued =
              for {thread, type} <- work do
                {:ok, id} = Effects.enqueue(thread, type, args(type, thread, home))
                {thread, type, id}
              end

            :ok = Effects.drain(nil, 30_000)
            executed = collect_executed([])

            in_order =
              Enum.all?(@threads, fn thread ->
                mine = for {^thread, _type, id} <- enqueued, do: id
                Enum.filter(executed, &(&1 in mine)) == mine
              end)

            settled =
              Enum.all?(enqueued, fn {thread, type, id} ->
                case Enum.find(Effects.effects(thread), &(&1["id"] == id)) do
                  nil -> type != "unknown.kind"
                  %{"status" => "failed", "attempts" => 1} -> type == "unknown.kind"
                  _ -> false
                end
              end)

            Application.delete_env(:hal_c2, :effects_hook)
            HalC2.Prop.stop_services()
            in_order and settled
          end,
          fn -> %{work: work} end
        )
      end
    end
  end

  property "a restart cancels provider-bound work and replays safe work",
    numtests: HalC2.Prop.numtests(25) do
    forall left <-
             list(
               {oneof(Enum.map(@bound ++ @safe, &exactly/1)),
                oneof([exactly("pending"), exactly("running")]), integer(0, 2)}
             ) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            home = services()
            sup = Process.get({HalC2.Prop, :services})
            :ok = Supervisor.terminate_child(sup, HalC2.Orchestration.Effects)

            fabricated =
              left
              |> Enum.with_index(1)
              |> Enum.map(fn {{type, status, attempts}, index} ->
                record = %{
                  "id" => "effect:left-#{index}",
                  "threadId" => "t1",
                  "type" => type,
                  "lane" => if(type == "thread-title.generate", do: "title", else: "provider"),
                  "status" => status,
                  "attempts" => attempts,
                  "delays" => [],
                  "error" => nil,
                  "args" => args(type, "t1", home),
                  "createdAt" => Entities.now(),
                  "updatedAt" => Entities.now()
                }

                HalC2.Store.put_meta("effect:t1:#{record["id"]}", JSON.encode!(record))
                record
              end)

            {:ok, _} = Supervisor.restart_child(sup, HalC2.Orchestration.Effects)
            :ok = Effects.drain(nil, 30_000)
            records = Effects.effects("t1")

            classified =
              Enum.all?(fabricated, fn record ->
                after_restart = Enum.find(records, &(&1["id"] == record["id"]))

                if record["type"] in @bound do
                  after_restart != nil and after_restart["status"] == "cancelled" and
                    after_restart["error"] == @process_ended and
                    after_restart["attempts"] == record["attempts"]
                else
                  # Ran again: done (its record is deleted) or failed with a try spent.
                  after_restart == nil or
                    (after_restart["status"] == "failed" and
                       after_restart["attempts"] > record["attempts"])
                end
              end)

            HalC2.Prop.stop_services()
            classified
          end,
          fn -> %{left: left} end
        )
      end
    end
  end

  property "a boot keeps a thread's newest settled failures, none older than a week",
    numtests: HalC2.Prop.numtests(25) do
    forall settled <-
             let(
               count <- integer(0, 130),
               do:
                 vector(
                   count,
                   {oneof([exactly("failed"), exactly("cancelled")]),
                    oneof(Enum.map([0, 1, 6, 8, 10], &exactly/1))}
                 )
             ) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            _home = services()
            sup = Process.get({HalC2.Prop, :services})
            :ok = Supervisor.terminate_child(sup, HalC2.Orchestration.Effects)
            now = DateTime.utc_now()

            fabricated =
              settled
              |> Enum.with_index(1)
              |> Enum.map(fn {{status, days}, index} ->
                at =
                  now
                  |> DateTime.add(-days, :day)
                  |> DateTime.add(-index, :minute)
                  |> DateTime.truncate(:millisecond)

                record = %{
                  "id" => "effect:settled-#{index}",
                  "threadId" => "t1",
                  "type" => "terminal.cleanup",
                  "lane" => "provider",
                  "status" => status,
                  "attempts" => 1,
                  "delays" => [],
                  "error" => "earlier",
                  "args" => %{},
                  "createdAt" => DateTime.to_iso8601(at),
                  "updatedAt" => DateTime.to_iso8601(at)
                }

                HalC2.Store.put_meta("effect:t1:#{record["id"]}", JSON.encode!(record))
                record
              end)

            {:ok, _} = Supervisor.restart_child(sup, HalC2.Orchestration.Effects)
            # Through the worker, so its boot sweep has run before rows are read.
            :ok = Effects.drain(nil, 30_000)

            want =
              fabricated
              |> Enum.sort_by(& &1["updatedAt"], :desc)
              |> Enum.take(100)
              |> Enum.filter(fn record ->
                {:ok, at, _} = DateTime.from_iso8601(record["updatedAt"])
                DateTime.diff(now, at, :millisecond) <= 7 * 24 * 60 * 60 * 1000
              end)
              |> MapSet.new(& &1["id"])

            kept = MapSet.new(Effects.effects("t1"), & &1["id"])
            :ok = Effects.drop_thread("t1")
            dropped = Effects.effects("t1") == []

            HalC2.Prop.stop_services()
            kept == want and dropped
          end,
          fn -> %{settled: settled} end
        )
      end
    end
  end

  # A stop whose provider never answers (hal-c2#2430). Each stop hangs on its first
  # `hangs` tries; the worker's clock is the test's, which fires a try's time limit
  # once that try hangs and lets every retry wait pass at once. A try that hangs gives
  # up at 30 seconds and is retried; five that hang fail the stop; one that answers
  # ends it. A restart while a stop hangs cancels it, as it does all provider-bound
  # work. Whichever way a stop ends, its lane runs what queued behind it, and a time
  # limit that fires after its try answered changes nothing.
  property "a stop that hangs gives up each try at its limit and frees its lane",
    numtests: HalC2.Prop.numtests(25) do
    forall stops <-
             list(
               {oneof(Enum.map(@threads, &exactly/1)), oneof([integer(0, 5), exactly(:restart)])}
             ) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            _home = services()
            Application.put_env(:hal_c2, :effects_hook, {__MODULE__, :hang, [self()]})
            Application.put_env(:hal_c2, :effects_timer, {__MODULE__, :clock, [self()]})

            ok =
              Enum.all?(stops, fn {thread, hangs} ->
                (stop(thread, hangs) and lane_free?(thread))
                |> when_fail(IO.puts("stop #{inspect({thread, hangs})} failed"))
              end)

            Application.delete_env(:hal_c2, :effects_hook)
            Application.delete_env(:hal_c2, :effects_timer)
            HalC2.Prop.stop_services()
            ok
          end,
          fn -> %{stops: stops} end
        )
      end
    end
  end

  # A provider that never answers on one thread (upstream #35027). Its turn start hangs
  # with no time limit while work lands on every thread. The other threads' work runs to
  # the end, in order, while it hangs; the hung thread's own work waits behind it. When
  # the provider answers, the thread's work runs after it in order. When the server
  # process ends instead, the restart cancels the hung start (it was bound to a provider
  # process) and runs the thread's waiting work again, still in order.
  property "a provider that hangs holds back only its own thread's effects",
    numtests: HalC2.Prop.numtests(25) do
    forall [work, ending] <- [
             list(
               {oneof(Enum.map(~w(t1 t2 t3), &exactly/1)),
                oneof([exactly("terminal.cleanup"), exactly("unknown.kind")])}
             ),
             oneof([exactly(:answer), exactly(:restart)])
           ] do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            home = services()
            Application.put_env(:hal_c2, :effects_hook, {__MODULE__, :hang_start, [self()]})

            {:ok, hung} = Effects.enqueue("t1", "provider-turn.start", %{"runId" => "run-x"})

            holder =
              receive do
                {:hung_start, ^hung, pid} -> pid
              after
                10_000 -> raise "the turn start never ran"
              end

            enqueued =
              for {thread, type} <- work do
                {:ok, id} = Effects.enqueue(thread, type, args(type, thread, home))
                {thread, id}
              end

            others_done =
              Enum.all?(~w(t2 t3), fn thread ->
                mine = for {^thread, id} <- enqueued, do: id
                :ok == Effects.drain(thread, 30_000) and executed(thread) == mine
              end)

            mine = for {"t1", id} <- enqueued, do: id
            held_back = executed("t1") == [] and pending?("t1", mine)

            {t1_ok, seen} =
              case ending do
                :answer ->
                  send(holder, {:answer, hung})
                  :ok = Effects.drain(nil, 30_000)
                  # The start ran first (`held_back`); what waited behind it runs now.
                  seen = executed("t1")
                  {seen == mine, seen}

                :restart ->
                  sup = Process.get({HalC2.Prop, :services})
                  :ok = Supervisor.terminate_child(sup, HalC2.Orchestration.Effects)
                  {:ok, _} = Supervisor.restart_child(sup, HalC2.Orchestration.Effects)
                  :ok = Effects.drain(nil, 30_000)

                  seen = executed("t1")

                  {match?(
                     %{"status" => "cancelled", "error" => @process_ended},
                     Enum.find(Effects.effects("t1"), &(&1["id"] == hung))
                   ) and seen == mine, seen}
              end

            records = Effects.effects("t1")
            Application.delete_env(:hal_c2, :effects_hook)
            HalC2.Prop.stop_services()

            (others_done and held_back and t1_ok)
            |> when_fail(
              IO.puts("""
              others_done=#{others_done} held_back=#{held_back} t1_ok=#{t1_ok}
              t1 queued: #{inspect(mine)}
              t1 ran:    #{inspect(seen)}
              t1 left:   #{inspect(Enum.map(records, &Map.take(&1, ~w(id type status error createdAt))))}
              """)
            )
          end,
          fn -> %{work: work, ending: ending} end
        )
      end
    end
  end

  @doc false
  def hang_start(test, :execute, %{"type" => "provider-turn.start", "id" => id}) do
    send(test, {:hung_start, id, self()})

    receive do
      {:answer, ^id} -> :ok
    after
      60_000 -> :ok
    end
  end

  def hang_start(test, :execute, record),
    do: send(test, {:executed, record["threadId"], record["id"]})

  # The effects of `thread` that ran since the last look, in the order they ran.
  defp executed(thread, acc \\ []) do
    receive do
      {:executed, ^thread, id} -> executed(thread, [id | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp pending?(thread, ids) do
    records = Map.new(Effects.effects(thread), &{&1["id"], &1["status"]})
    Enum.all?(ids, &(records[&1] == "pending"))
  end

  @doc false
  def hang(test, :execute, %{"type" => "provider-turn.interrupt"} = record) do
    if record["attempts"] <= hangs(record["args"]["hangs"]) do
      send(test, {:hung, record["id"], record["attempts"]})
      # Longer than any case: the time limit the test fires, or the restart, ends it.
      Process.sleep(60_000)
    end

    :ok
  end

  def hang(test, :execute, record), do: send(test, {:executed, record["id"]})

  defp hangs(:restart), do: 5
  defp hangs(n), do: n

  @doc false
  def clock(_test, _ms, {:retry, _} = message), do: send(self(), message)
  def clock(test, ms, message), do: send(test, {:timer, ms, message, self()})

  defp stop(thread, hangs) do
    test = self()
    ref = make_ref()

    spawn(fn ->
      args = %{"runId" => "run-x", "hangs" => hangs}

      result =
        try do
          Effects.run_now(thread, "provider-turn.interrupt", args, nil)
        catch
          :exit, reason -> {:exit, reason}
        end

      send(test, {:stopped, ref, result})
    end)

    {limits, result} = drive(ref, hangs, [])
    fire_stale_timers()
    # Through the worker, so a restarted one has swept before records are read.
    :ok = Effects.drain(nil, 30_000)
    records = Effects.effects(thread)
    failed = Enum.filter(records, &(&1["status"] == "failed"))
    cancelled = Enum.filter(records, &(&1["status"] == "cancelled"))
    Enum.each(records, &HalC2.Store.delete_meta("effect:#{thread}:#{&1["id"]}"))

    case hangs do
      :restart ->
        match?({:exit, _}, result) and
          match?([%{"error" => @process_ended, "attempts" => 1}], cancelled)

      5 ->
        limits == List.duplicate(30_000, 5) and
          match?({:error, "The effect gave up after 30 seconds" <> _}, result) and
          match?(
            [%{"attempts" => 5, "error" => "The effect gave up after 30 seconds" <> _}],
            failed
          )

      n ->
        limits == List.duplicate(30_000, n) and failed == [] and cancelled == [] and
          not match?({:error, _}, result)
    end
  end

  # Fires the time limit of each try that hangs, or restarts the worker under the first
  # one, until the stop answers; returns the limits fired and the stop's answer.
  defp drive(ref, hangs, limits) do
    receive do
      {:hung, id, attempt} when hangs == :restart ->
        receive do
          {:timer, _, {:attempt_timeout, ^id, ^attempt}, _} -> :ok
        after
          30_000 -> raise "the try that hangs has no time limit"
        end

        sup = Process.get({HalC2.Prop, :services})
        :ok = Supervisor.terminate_child(sup, HalC2.Orchestration.Effects)
        {:ok, _} = Supervisor.restart_child(sup, HalC2.Orchestration.Effects)
        drive(ref, hangs, limits)

      {:hung, id, attempt} ->
        receive do
          {:timer, ms, {:attempt_timeout, ^id, ^attempt} = message, worker} ->
            send(worker, message)
            drive(ref, hangs, [ms | limits])
        after
          30_000 -> raise "the try that hangs has no time limit"
        end

      {:stopped, ^ref, result} ->
        {Enum.reverse(limits), result}
    after
      30_000 -> raise "the stop neither hung nor answered"
    end
  end

  # A limit that fires after its try answered (or after a restart) finds nothing to do.
  defp fire_stale_timers do
    receive do
      {:timer, _ms, message, _worker} ->
        if worker = Process.whereis(Effects), do: send(worker, message)
        fire_stale_timers()
    after
      0 -> :ok
    end
  end

  defp lane_free?(thread) do
    {:ok, id} = Effects.enqueue(thread, "terminal.cleanup", %{})
    :ok = Effects.drain(nil, 30_000)

    receive do
      {:executed, ^id} -> true
    after
      0 -> false
    end
  end

  # Effects that note how far they got (#3738). Every try runs held, and the case says
  # what it does: note something, fail, or end. The model is each thread's effects in the
  # order they were recorded; the first that is `:live` is the one running. After every
  # step the worker and its rows agree with it: who is unfinished, with which note, and
  # how the rest settled. Each try must see its own effect's last note, or none, and
  # `"interrupted"` exactly when a restart queued it again.
  property "what an effect notes is its own, and says who is unfinished, over restarts",
    numtests: HalC2.Prop.numtests(60) do
    forall ops <- list(noting_op()) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            _home = services()
            HalC2.Prop.put_env(:effects_hook, {__MODULE__, :play, [self()]})
            HalC2.Prop.put_env(:effects_timer, {__MODULE__, :clock, [self()]})

            model =
              Enum.reduce(ops, %{"t1" => [], "t2" => []}, fn op, model ->
                op |> noting(model) |> agreed!(op)
              end)

            # What still runs ends, and nothing else ever ran.
            model = Enum.reduce(@threads, model, &agreed!(ended(&2, &1), {:end_all, &1}))
            :ok = Effects.drain(nil, 30_000)
            quiet = not_running?()
            HalC2.Prop.stop_services()

            quiet
            |> when_fail(IO.puts("an effect ran that should not have: #{inspect(model)}"))
            |> aggregate(Enum.map(ops, &if(is_tuple(&1), do: elem(&1, 0), else: &1)))
          end,
          fn -> %{ops: ops} end
        )
      end
    end
  end

  defp noting_op do
    thread = oneof(Enum.map(@threads, &exactly/1))

    # One that ends done, one that ends refused, one tied to its provider process.
    type =
      oneof(Enum.map(~w(terminal.cleanup unknown.kind provider-turn.start), &exactly/1))

    frequency([
      {4, {:enqueue, thread, type}},
      {5, {:note, thread, integer(1, 9)}},
      {2, {:fail, thread}},
      {4, {:give_up, thread}},
      {2, {:end, thread}},
      {1, {:finish, thread, integer(0, 3)}},
      {1, {:cancel, thread}},
      {3, exactly(:restart)}
    ])
  end

  @doc false
  def play(test, :execute, record) do
    send(test, {:playing, record["threadId"], record, self()})
    played(test, record["id"])
  end

  defp played(test, id) do
    receive do
      {:note, progress} ->
        :ok = Effects.note(id, progress)
        send(test, {:noted, id})
        played(test, id)

      :fail ->
        raise "it broke"

      :end ->
        :ok
    after
      60_000 -> raise "nobody said what the effect does"
    end
  end

  defp noting({:enqueue, thread, type}, model) do
    {:ok, id} = Effects.enqueue(thread, type, %{"runId" => "run-x"})

    effect = %{
      id: id,
      type: type,
      status: :live,
      attempts: 0,
      note: nil,
      interrupted: nil,
      pid: nil
    }

    model |> Map.update!(thread, &(&1 ++ [effect])) |> runs(thread)
  end

  defp noting({:note, thread, step}, model) do
    with_running(model, thread, fn %{id: id} = effect ->
      send(effect.pid, {:note, %{"step" => step}})
      receive do: ({:noted, ^id} -> :ok), after: (10_000 -> raise("the note was not taken"))
      %{effect | note: %{"step" => step}}
    end)
  end

  defp noting({:fail, thread}, model), do: failed(model, thread)

  defp noting({:give_up, thread}, model) do
    case running(model[thread]) do
      nil -> model
      %{id: id} -> give_up(model, thread, id)
    end
  end

  defp noting({:end, thread}, model) do
    model
    |> with_running(thread, fn effect ->
      send(effect.pid, :end)
      # A refusal is settled: nothing of it is left to do, whatever it noted.
      if effect.type == "unknown.kind",
        do: %{effect | status: :failed, note: nil, pid: nil},
        else: %{effect | status: :done, pid: nil}
    end)
    |> runs(thread)
  end

  defp noting({:finish, thread, index}, model) do
    case Enum.at(unfinished(model[thread]), index) do
      nil ->
        model

      effect ->
        :ok = Effects.finished(effect.id)
        update(model, thread, effect.id, &%{&1 | status: :done})
    end
  end

  defp noting({:cancel, thread}, model) do
    :ok = Effects.cancel_thread(thread)

    Map.update!(model, thread, fn effects ->
      left = unfinished(effects)

      for effect <- effects,
          do:
            if(effect.status == :live or effect in left,
              do: %{effect | status: :cancelled, pid: nil},
              else: effect
            )
    end)
  end

  # What waited, ran or was unfinished runs again in its order; what was tied to the
  # provider's process is cancelled.
  defp noting(:restart, model) do
    HalC2.Prop.restart_service(Effects)

    Enum.reduce(@threads, model, fn thread, model ->
      model
      |> Map.update!(thread, fn effects ->
        left = unfinished(effects)

        for effect <- effects do
          cond do
            effect.status != :live and effect not in left -> effect
            effect.type in @bound -> %{effect | status: :ended, pid: nil}
            true -> %{effect | status: :live, interrupted: true, pid: nil}
          end
        end
      end)
      |> runs(thread)
    end)
  end

  defp give_up(model, thread, id) do
    model = failed(model, thread)

    case Enum.find(model[thread], &(&1.id == id)) do
      %{status: :live} -> give_up(model, thread, id)
      _ -> model
    end
  end

  # The running try breaks: it is tried again at once, five times in all, or it failed.
  defp failed(model, thread) do
    model
    |> with_running(thread, fn effect ->
      send(effect.pid, :fail)
      %{effect | status: if(effect.attempts < 5, do: :live, else: :failed), pid: nil}
    end)
    |> runs(thread)
  end

  defp ended(model, thread) do
    case running(model[thread]) do
      nil -> model
      _ -> {:end, thread} |> noting(model) |> ended(thread)
    end
  end

  # The thread's first live effect starts, unless it runs already: its try sees what the
  # model says it does.
  defp runs(model, thread) do
    case running(model[thread]) do
      %{pid: nil, id: id} = effect ->
        {record, pid} =
          receive do
            {:playing, ^thread, record, pid} -> {record, pid}
          after
            10_000 -> raise "#{inspect(effect)} never ran"
          end

        effect = %{effect | attempts: effect.attempts + 1, pid: pid}

        same!(
          "the try",
          {record["id"], record["attempts"], record["progress"], record["interrupted"]},
          {id, effect.attempts, effect.note, effect.interrupted}
        )

        update(model, thread, id, fn _ -> effect end)

      nil ->
        # What ran last has settled.
        :ok = Effects.drain(thread, 30_000)
        model

      _ ->
        model
    end
  end

  defp running(effects), do: Enum.find(effects, &(&1.status == :live))
  defp unfinished(effects), do: Enum.filter(effects, &(&1.status == :failed and &1.note != nil))

  defp with_running(model, thread, fun) do
    case running(model[thread]) do
      nil -> model
      effect -> update(model, thread, effect.id, fn _ -> fun.(effect) end)
    end
  end

  defp update(model, thread, id, fun),
    do:
      Map.update!(model, thread, fn effects ->
        Enum.map(effects, &if(&1.id == id, do: fun.(&1), else: &1))
      end)

  defp agreed!(model, op) do
    for thread <- @threads do
      effects = model[thread]

      same!(
        "#{thread} unfinished after #{inspect(op)}",
        for(record <- Effects.unfinished(thread), do: {record["id"], record["progress"]}),
        for(effect <- unfinished(effects), do: {effect.id, effect.note})
      )

      same!(
        "#{thread} recorded after #{inspect(op)}",
        for(record <- Effects.effects(thread), do: recorded(record)),
        for(%{status: status} = effect <- effects, status != :done, do: recorded(effect))
      )
    end

    model
  end

  # How an effect's row and the model's effect both read.
  defp recorded(%{"id" => id, "status" => status} = row) do
    status =
      case status do
        "cancelled" -> if row["error"] == @process_ended, do: :ended, else: :cancelled
        "failed" -> :failed
        _ -> :live
      end

    {id, status, row["attempts"], row["progress"]}
  end

  defp recorded(effect), do: {effect.id, effect.status, effect.attempts, effect.note}

  defp same!(_what, same, same), do: :ok

  defp same!(what, seen, want),
    do: raise("#{what}: #{inspect(seen)}, where the model has #{inspect(want)}")

  defp not_running? do
    receive do
      {:playing, _, _, _} -> false
    after
      0 -> true
    end
  end

  # The worker crashes and is started again while the runtimes go on (hal-c2#4225), with
  # turns whose start has not reached it yet (`:unsent`), waits behind other work of the
  # thread, or runs, a runtime having taken the turn or not. A turn nobody had taken fails,
  # with one error in its thread; one a runtime took goes on until that ends it, and so
  # does each later turn, however often the worker crashes. `lane` is what the worker has of
  # the thread, first to run first; `run` its turn in progress and who has that.
  property "a worker that crashes fails the turns it had yet to start, and no other",
    numtests: HalC2.Prop.numtests(60) do
    forall ops <- list(start_op()) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            _home = services(crashable: true)
            HalC2.Prop.put_env(:effects_hook, {__MODULE__, :play, [self()]})
            HalC2.Prop.put_env(:unrecorded_retry_ms, 1)
            :erlang.trace(Process.whereis(TurnWatch), true, [:receive])
            {:ok, runtime} = Agent.start_link(fn -> nil end)
            for thread <- @threads, do: create_thread(thread)

            idle = %{runs: %{}, run: nil, lane: [], swept: []}
            model = Map.new(@threads, &{&1, idle})

            Enum.reduce(ops, model, fn op, model ->
              op |> starting(model, runtime) |> starts_agreed!(op)
            end)

            HalC2.Prop.stop_services()
            Agent.stop(runtime)
            flush_traces()
            aggregate(true, Enum.map(ops, &if(is_tuple(&1), do: elem(&1, 0), else: &1)))
          end,
          fn -> %{ops: ops} end
        )
      end
    end
  end

  defp start_op do
    thread = oneof(Enum.map(@threads, &exactly/1))

    frequency([
      {5, {:hand, thread, oneof([exactly(:sent), exactly(:behind), exactly(:unsent)])}},
      {4, {:take, thread}},
      {3, {:go, thread}},
      {2, {:finish, thread}},
      {4, exactly(:crash)}
    ])
  end

  # A turn is accepted, and its start handed to the worker as `Orchestration.dispatch/1`
  # does, or about to be.
  defp starting({:hand, thread, how}, model, _runtime) do
    case model[thread] do
      %{run: nil} = lane ->
        lane =
          if how == :behind and lane.lane == [],
            do: sent(lane, thread, "terminal.cleanup"),
            else: lane

        ordinal = map_size(lane.runs) + 1
        run = "#{thread}-run-#{ordinal}"

        change(thread, fn _stream ->
          [
            Orchestration.create("run", run, %{
              "id" => run,
              "threadId" => thread,
              "status" => "starting",
              "ordinal" => ordinal,
              "providerInstanceId" => "codex",
              "rootNodeId" => "node-#{run}"
            })
          ]
        end)

        :ok = TurnWatch.starting(thread, run)
        lane = %{lane | runs: Map.put(lane.runs, run, {"starting", 0}), run: {run, :unsent}}
        Map.put(model, thread, if(how == :unsent, do: lane, else: send_start(lane, thread)))

      _ ->
        model
    end
  end

  # A runtime takes the turn from its running start, which goes on.
  defp starting({:take, thread}, model, runtime) do
    case model[thread] do
      %{run: {run, :worker}, lane: [%{type: "provider-turn.start"}]} = lane ->
        :ok =
          Agent.get(runtime, fn _ ->
            :ok = TurnWatch.claim(thread, run)

            TurnWriter.commit_active(%{thread_id: thread}, run, fn stream ->
              started = %{"status" => "running", "startedAt" => Entities.now()}
              [Orchestration.upsert(stream, "run", run, &Map.merge(&1, started))]
            end)
          end)

        runs = Map.put(lane.runs, run, {"running", 0})
        Map.put(model, thread, %{lane | run: {run, :runtime}, runs: runs})

      _ ->
        model
    end
  end

  # The start reaches the worker, or what runs there ends: a start only once a runtime
  # has its turn.
  defp starting({:go, thread}, model, _runtime) do
    case model[thread] do
      %{run: {_run, :unsent}} = lane ->
        Map.put(model, thread, send_start(lane, thread))

      %{run: {_run, :worker}, lane: [%{type: "provider-turn.start"}]} ->
        model

      %{lane: [%{pid: pid, type: type} | rest]} = lane ->
        # Gone, it has answered the worker: one a crash finds unanswered would run again.
        ref = Process.monitor(pid)
        send(pid, :end)

        receive do
          {:DOWN, ^ref, :process, _, _} -> :ok
        after
          10_000 -> raise "the #{type} of #{thread} never ended"
        end

        rest = plays(rest, thread)
        if type == "provider-turn.start", do: TurnWatch.start_answered(elem(lane.run, 0))
        Map.put(model, thread, %{lane | lane: rest})

      _ ->
        model
    end
  end

  # The runtime ends the turn it took, once its start answered.
  defp starting({:finish, thread}, model, _runtime) do
    case model[thread] do
      %{run: {run, :runtime}, lane: []} = lane ->
        change(thread, fn stream ->
          [Orchestration.upsert(stream, "run", run, &Map.put(&1, "status", "completed"))]
        end)

        TurnWatch.release(run)

        Map.put(model, thread, %{lane | run: nil, runs: Map.put(lane.runs, run, {"completed", 0})})

      _ ->
        model
    end
  end

  defp starting(:crash, model, _runtime) do
    :ok = HalC2.Prop.crash_service(Effects)

    Map.new(model, fn {thread, lane} ->
      {starts, rest} = Enum.split_with(lane.lane, &(&1.type == "provider-turn.start"))
      lane = %{lane | lane: plays(rest, thread), swept: lane.swept ++ Enum.map(starts, & &1.id)}

      case lane.run do
        {run, who} when who in [:unsent, :worker] ->
          await_ended(run)
          {thread, %{lane | run: nil, runs: Map.put(lane.runs, run, {"failed", 1})}}

        _ ->
          {thread, lane}
      end
    end)
  end

  defp send_start(%{run: {run, :unsent}} = lane, thread),
    do: %{sent(lane, thread, "provider-turn.start", run) | run: {run, :worker}}

  # The worker takes an effect, which runs at once if nothing is before it.
  defp sent(lane, thread, type, run \\ nil) do
    {:ok, id} = Effects.enqueue(thread, type, %{"runId" => run})
    %{lane | lane: plays(lane.lane ++ [%{id: id, type: type, pid: nil}], thread)}
  end

  # The first effect of the lane runs, held by the hook (`play/3`).
  defp plays([%{id: id} = effect | rest], thread) do
    if effect.pid && Process.alive?(effect.pid) do
      [effect | rest]
    else
      receive do
        {:playing, ^thread, %{"id" => ^id}, pid} -> [%{effect | pid: pid} | rest]
      after
        10_000 -> raise "#{inspect(effect)} never ran"
      end
    end
  end

  defp plays([], _thread), do: []

  defp create_thread(thread) do
    change(thread, fn _stream ->
      [Orchestration.create("thread", thread, %{"id" => thread, "title" => "Watched"})]
    end)
  end

  defp change(thread, fun),
    do: :ok = HalC2.Streams.transact(thread, :thread, fn stream -> {fun.(stream), :ok} end)

  # TurnWatch heard that its try at ending `run` ended it.
  defp await_ended(run) do
    receive do
      {:trace, _watch, :receive, {:attempted, ^run, :ok}} -> :ok
    after
      10_000 -> raise "#{run} never ended"
    end
  end

  defp starts_agreed!(model, op) do
    # Through the worker and the watch, so both have handled what came before.
    _ = :sys.get_state(Effects)
    watch = :sys.get_state(TurnWatch)

    for {thread, lane} <- model do
      stream = HalC2.Streams.state(thread)
      items = StreamState.list(stream, "turn-item")

      runs =
        Map.new(StreamState.list(stream, "run"), fn %{"id" => run, "status" => status} ->
          {run, {status, Enum.count(items, &(&1["type"] == "error" and &1["runId"] == run))}}
        end)

      same!("the runs of #{thread} after #{inspect(op)}", runs, lane.runs)

      swept =
        for %{"status" => "cancelled", "error" => @process_ended} = row <- Effects.effects(thread),
            do: row["id"]

      same!("the starts of #{thread} swept by #{inspect(op)}", swept, lane.swept)
    end

    claims = Map.new(watch.claims, fn {run, claim} -> {run, tuple_size(claim) == 4} end)
    want = for {_, %{run: {run, who}}} <- model, into: %{}, do: {run, who != :runtime}
    same!("what TurnWatch holds a start for after #{inspect(op)}", claims, want)
    same!("the ends still to record after #{inspect(op)}", watch.pending, %{})
    nothing_else_runs!(op)
    model
  end

  defp nothing_else_runs!(op),
    do: not_running?() || raise("an effect ran after #{inspect(op)} that should not have")

  defp flush_traces do
    receive do
      {:trace, _, _, _} -> flush_traces()
    after
      0 -> :ok
    end
  end

  # Archive closes the thread's terminals, and a thread unarchived may open them
  # again under the same ids. Provider work held on the thread for the whole case
  # puts anything queued behind it last: a terminal is running exactly while the
  # model says it was opened since the last archive, then and after the drain.
  # A race archives while another client unarchives and opens a terminal at once:
  # whichever order they land in, a terminal opened after the unarchive runs on.
  property "an archive closes the terminals it found, never ones opened after unarchiving",
    numtests: HalC2.Prop.numtests(25) do
    forall ops <-
             list(
               oneof([
                 exactly(:archive),
                 exactly(:unarchive),
                 exactly({:open, "term-1"}),
                 exactly({:open, "term-2"}),
                 exactly({:race, "term-1"}),
                 exactly({:race, "term-2"})
               ])
             ) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            home = services(terminals: true)
            work = Path.join(home, "work")
            File.mkdir_p!(work)
            shell = System.get_env("SHELL")
            System.put_env("SHELL", System.find_executable("cat"))
            Application.put_env(:hal_c2, :effects_hook, {__MODULE__, :hold, [self()]})

            {:ok, _} =
              HalC2.Orchestration.dispatch(%{
                "type" => "thread.create",
                "threadId" => "t1",
                "projectId" => "project-1",
                "title" => "Thread t1",
                "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4"},
                "runtimeMode" => "full-access",
                "interactionMode" => "default",
                "worktreePath" => work
              })

            {:ok, held} = Effects.enqueue("t1", "provider-turn.start", %{"runId" => "run-held"})

            holder =
              receive do
                {:held, ^held, pid} -> pid
              after
                10_000 -> raise "the held provider work never started"
              end

            {model, agreed} =
              Enum.reduce(ops, {%{archived: false, open: MapSet.new()}, true}, fn op,
                                                                                  {model, ok} ->
                model = step(op, model, work)
                {model, ok and live("t1") == model.open}
              end)

            send(holder, {:release, held})
            :ok = Effects.drain(nil, 30_000)
            settled = live("t1") == model.open

            HalC2.Terminal.close(%{"threadId" => "t1"})
            Application.delete_env(:hal_c2, :effects_hook)
            HalC2.Prop.stop_services()
            if shell, do: System.put_env("SHELL", shell), else: System.delete_env("SHELL")

            (agreed and settled)
            |> when_fail(IO.puts("ops: #{inspect(ops)}\nmodel: #{inspect(model)}"))
          end,
          fn -> %{ops: ops} end
        )
      end
    end
  end

  @doc false
  def hold(test, :execute, %{"type" => "provider-turn.start", "id" => id}) do
    send(test, {:held, id, self()})

    receive do
      {:release, ^id} -> :ok
    after
      60_000 -> :ok
    end
  end

  def hold(_test, _stage, _record), do: :ok

  defp step(:archive, %{archived: false} = model, _work) do
    {:ok, _} = HalC2.Orchestration.dispatch(%{"type" => "thread.archive", "threadId" => "t1"})
    %{model | archived: true, open: MapSet.new()}
  end

  defp step(:unarchive, %{archived: true} = model, _work) do
    {:ok, _} = HalC2.Orchestration.dispatch(%{"type" => "thread.unarchive", "threadId" => "t1"})
    %{model | archived: false}
  end

  defp step({:open, terminal}, %{archived: false} = model, work) do
    {:ok, _} =
      HalC2.Terminal.open(%{"threadId" => "t1", "terminalId" => terminal, "cwd" => work})

    %{model | open: MapSet.put(model.open, terminal)}
  end

  # The archive lands first or the unarchive does. If the unarchive was refused, the
  # archive stands and nothing runs. If it went through, the thread is active, the
  # terminal it opened runs, and of the others only those the archive found after
  # it may (the cleanup then stood down): the live set is the model's from then on.
  defp step({:race, terminal}, %{archived: false} = model, work) do
    archive =
      Task.async(fn ->
        HalC2.Orchestration.dispatch(%{"type" => "thread.archive", "threadId" => "t1"})
      end)

    reopen =
      Task.async(fn ->
        with {:ok, _} <-
               HalC2.Orchestration.dispatch(%{"type" => "thread.unarchive", "threadId" => "t1"}) do
          {:ok, _} =
            HalC2.Terminal.open(%{"threadId" => "t1", "terminalId" => terminal, "cwd" => work})

          :opened
        end
      end)

    {:ok, _} = Task.await(archive, 60_000)

    case Task.await(reopen, 60_000) do
      {:error, _} ->
        %{model | archived: true, open: MapSet.new()}

      :opened ->
        live = live("t1")

        unless MapSet.member?(live, terminal) and
                 MapSet.subset?(live, MapSet.put(model.open, terminal)),
               do: raise("after the race: #{inspect(live)}, opened #{terminal}")

        %{model | archived: false, open: live}
    end
  end

  # Archiving an archived thread, unarchiving an active one: refused, nothing changes.
  defp step(op, model, _work) when op in [:archive, :unarchive] do
    type = if op == :archive, do: "thread.archive", else: "thread.unarchive"
    {:error, _} = HalC2.Orchestration.dispatch(%{"type" => type, "threadId" => "t1"})
    model
  end

  # Only an active thread's terminals are opened, and only an active one races.
  defp step({op, _}, model, _work) when op in [:open, :race], do: model

  # The thread's terminals whose process lives (a closed one leaves the registry a
  # moment after it ends).
  defp live(thread_id) do
    thread_id
    |> HalC2.Terminal.running()
    |> Enum.filter(fn terminal ->
      Enum.any?(
        Registry.lookup(HalC2.Terminal.Registry, {thread_id, terminal}),
        fn {pid, _} -> Process.alive?(pid) end
      )
    end)
    |> MapSet.new()
  end

  defp collect_executed(acc) do
    receive do
      {:executed, id} -> collect_executed([id | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  # The least each kind needs to run against an empty thread in a scratch home.
  defp args("checkpoint.capture", _thread, home) do
    %{
      "cwd" => home,
      "scopeId" => "scope",
      "runOrdinal" => 1,
      "runId" => "run-x",
      "rootNodeId" => "node-x",
      "at" => Entities.now()
    }
  end

  defp args("provider-runtime.continue", thread, _home),
    do: %{
      "command" => %{
        "type" => "thread.visit",
        "threadId" => thread,
        "visitedAt" => Entities.now()
      }
    }

  defp args("provider-thread.rollback", thread, _home) do
    %{
      "command" => %{
        "type" => "checkpoint.rollback",
        "threadId" => thread,
        "scopeId" => "scope",
        "checkpointId" => "checkpoint"
      }
    }
  end

  defp args("thread-title.generate", _thread, _home),
    do: %{"text" => "hi", "attachments" => [], "previous" => "Old title"}

  defp args(type, _thread, _home) when type in @bound,
    do: %{"runId" => "run-x", "requestId" => "request-x"}

  defp args(_type, _thread, _home), do: %{}

  defp services(opts \\ []) do
    home = HalC2.Prop.scratch_home("effects")

    terminals =
      if opts[:terminals],
        do: [
          Supervisor.child_spec({Registry, keys: :unique, name: HalC2.Terminal.Registry},
            id: :terminal_registry
          ),
          {DynamicSupervisor, name: HalC2.Terminal.Supervisor, strategy: :one_for_one},
          HalC2.Terminal.Hub,
          HalC2.WorkspaceLease
        ],
        else: []

    HalC2.Prop.start_services([
      {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
      HalC2.Streams,
      HalC2.Shell,
      HalC2.Settings,
      TurnWatch,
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
      if(opts[:crashable], do: HalC2.Prop.crashable(Effects), else: Effects)
      | terminals
    ])

    home
  end
end
