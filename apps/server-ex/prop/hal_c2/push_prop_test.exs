for file <- ~w(crypto payload web_push_plugin),
    do: Code.require_file("../../../../plugins/web-push/mc/#{file}.ex", __DIR__)

defmodule HalC2.PushPropTest do
  @moduledoc """
  Push — `HalC2.Push` deciding the alerts and the web-push plugin
  (`HalC2Plugins.WebPush`, its real package code) delivering them — against a model
  of two phones' registrations and three threads whose agents start and finish turns: phones
  register (muting some threads, with or without quiet hours from 22:00 to 07:00) and
  unregister, an endpoint starts answering 410, the clock moves by moments or hours,
  and both services restart, also with a turn finishing while the core is down. The core's alert events
  go straight to the plugin (its `:emit`), and the plugin reads the registrations
  from the core and drops them through it, as it does through the host.

  The phones' endpoints are this test: the plugin's `post` decrypts what it is given
  with the phone's key and notes the alert, or answers `:gone` for a dead endpoint. The
  clock is the model's, for both services. After every command the test drains both,
  so the model can say exactly which alerts each phone got. The promises checked:

    * a phone is alerted only while registered, never about a thread it muted, and
      about each finished turn exactly once;
    * a finished turn is told once its thread has stayed done for five seconds, also
      over a restart: not before, and not at all when the next turn starts meanwhile;
    * finished turns are sent then outside quiet hours, held during them, and sent
      together, grouped, when they end; a thread muted meanwhile is left out;
    * an endpoint that answers 410 is dropped and gets nothing more until the phone
      registers again;
    * registrations survive a restart, and a turn that finished before the core
      started is not alerted (pingdotgg/t3code#13340), nor is what another MC had when
      its rows first arrive; alerts held across a restart (the plugin's own file of
      them) are kept and sent when the quiet hours allow;
    * an approval or a secret the subagent under `t1` stops for is told at once, as
      `t1`'s and once, however the threads change and the core restarts while it waits,
      and whatever else it asks before that is answered; a question of its own is never
      told. A thread's own requests are each told once too, in whatever order they are
      answered: one that a newer one hid from the start is told when it shows;
    * what a subagent needs before the thread that started it is here is told, once, when
      that thread comes, unless it was answered by then or asked before the core started.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.Push
  alias HalC2Plugins.WebPush.Crypto, as: WebPush

  @moduletag timeout: :infinity

  @sessions ~w(s1 s2)
  @threads ~w(t1 t2 t3)
  # Works for t1.
  @subagent "c1"
  # Runs no turn: it only asks the user.
  @asker "q1"
  # 2030-01-01 12:00 UTC: quiet hours are 22:00 to 07:00 UTC.
  @start 1_893_499_200_000
  # How long a thread stays done before its finished turn is told.
  @stays_done 5_000
  @quiet %{
    "start" => 22 * 60,
    "end" => 7 * 60,
    "allowApprovals" => false,
    "utcOffsetMinutes" => 0
  }

  property "phones are alerted once for each finished turn they asked to hear about",
    numtests: HalC2.Prop.numtests(150),
    max_size: 40 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            home = scratch_home()
            setup_case(home)

            HalC2.Prop.start_services([
              {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
              HalC2.Streams,
              HalC2.Shell,
              {Push, clock: &clock/0, emit: &HalC2Plugins.WebPush.deliver_event/1},
              {HalC2Plugins.WebPush, %{}}
            ])

            create_threads()
            {history, state, result} = run_commands(__MODULE__, cmds)
            HalC2.Prop.stop_services()
            Application.delete_env(:hal_c2, :web_push)
            File.rm_rf!(home)

            (result == :ok)
            |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  # One evaluation can carry more due alerts than the plugin's per-phone
  # remembered window (256 ids). Heard both ways — as a channel notification
  # and through its own `web-push.notify` flow node — every alert in it must
  # still reach the phone once: the state machine above never builds a batch
  # that large, so this draws the batch size across the window instead.
  property "a batch larger than the remembered window heard both ways is pushed once",
    numtests: HalC2.Prop.numtests(25) do
    forall n <- oneof([choose(1, 5), choose(250, 280)]) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            home = scratch_home()
            setup_case(home)

            HalC2.Prop.start_services([
              {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
              HalC2.Streams,
              HalC2.Shell,
              {Push, clock: &clock/0, emit: &HalC2Plugins.WebPush.deliver_event/1},
              {HalC2Plugins.WebPush, %{}}
            ])

            _ = register("s1", [], false, 1)

            due =
              for i <- 1..n do
                %{
                  "id" => "b#{i}",
                  "kind" => "completed",
                  "title" => "B#{i}",
                  "environmentId" => "env",
                  "threadId" => "bt#{i}"
                }
              end

            event = %{"type" => "alert", "due" => due, "activity" => nil, "sentAt" => @start}
            HalC2Plugins.WebPush.deliver_event(event)
            :ok = HalC2Plugins.WebPush.drain()
            {:ok, %{}} = HalC2Plugins.WebPush.NotifyNode.run(%{"event" => event}, %{}, %{})

            got =
              case :ets.lookup(__MODULE__, {:alert, "s1"}) do
                [{{:alert, "s1"}, titles}] -> titles
                [] -> []
              end

            HalC2.Prop.stop_services()
            Application.delete_env(:hal_c2, :web_push)
            File.rm_rf!(home)

            (got == Enum.map(1..n, &"b#{&1}"))
            |> when_fail(IO.puts("batch of #{n}: got #{inspect(got)}"))
          end,
          fn -> %{n: n} end
        )
      end
    end
  end

  # --- model ----------------------------------------------------------------------

  # regs: `session => %{muted: [thread], quiet: boolean, endpoint: n}`; held: the
  # threads whose alerts a session's quiet hours hold, in order; dead: endpoints that
  # answer 410; endpoints: how many have been handed out; clock: the service's time.
  # started_at: when the service last started; appeared: threads of another MC shown so
  # far; peer_known: whether the service has had that MC's rows since it started.
  # waiting: when each thread that finished will have stayed done, `thread => ms`.
  # asks: the requests the subagent and the asker have open, `{n, kind}` newest first;
  # asked: how many were made; told: those that are no news; late: subagents whose starter
  # is not here, `k => true` while what they ask is news; starters: how many there were.
  def initial_state,
    do: %{
      regs: %{},
      held: %{},
      dead: MapSet.new(),
      endpoints: 0,
      clock: @start,
      started_at: @start,
      appeared: 0,
      peer_known: false,
      waiting: %{},
      asks: %{@subagent => [], @asker => []},
      asked: 0,
      told: MapSet.new(),
      late: %{},
      starters: 0
    }

  def command(state) do
    frequency(
      [
        {3,
         {:call, __MODULE__, :register,
          [oneof(@sessions), sublist(@threads), boolean(), state.endpoints + 1]}},
        {1, {:call, __MODULE__, :unregister, [oneof(@sessions)]}},
        {6, {:call, __MODULE__, :finish, [oneof(@threads), state.clock + 1000]}},
        {3, {:call, __MODULE__, :start_turn, [oneof(@threads)]}},
        {5, {:call, __MODULE__, :advance, [let(ms <- choose(1, 6_000), do: state.clock + ms)]}},
        {2,
         {:call, __MODULE__, :advance,
          [let(h <- choose(1, 12), do: state.clock + :timer.hours(h))]}},
        {1, {:call, __MODULE__, :restart, [state.clock + 1]}},
        {1, {:call, __MODULE__, :finish_while_down, [oneof(@threads), state.clock]}},
        {2,
         {:call, __MODULE__, :appear,
          [state.appeared + 1, oneof([state.started_at - 1, state.started_at, state.clock])]}},
        {1, {:call, __MODULE__, :join_empty, []}},
        {4,
         {:call, __MODULE__, :ask,
          [
            oneof([@subagent, @asker]),
            state.asked + 1,
            oneof([[kind()], [kind(), kind()]]),
            state.clock + 1000
          ]}},
        {1, {:call, __MODULE__, :late_ask, [state.starters + 1, state.clock + 1000]}}
      ] ++
        for {who, [_ | _] = open} <- state.asks do
          {3, {:call, __MODULE__, :answer, [who, oneof(for {n, _} <- open, do: n)]}}
        end ++
        for {k, _news} <- state.late, command <- [:starter_comes, :late_answer] do
          {1, {:call, __MODULE__, command, [k]}}
        end ++
        case Map.keys(state.regs) do
          [] -> []
          sessions -> [{1, {:call, __MODULE__, :gone, [oneof(sessions)]}}]
        end
    )
  end

  defp kind, do: oneof([:approval, :secret, :question])

  defp sublist(list),
    do:
      let(
        picks <- vector(length(list), boolean()),
        do: for({x, true} <- Enum.zip(list, picks), do: x)
      )

  def precondition(state, {:call, _, :register, [_, _, _, n]}), do: n == state.endpoints + 1
  def precondition(state, {:call, _, :finish, [_, at]}), do: at == state.clock + 1000
  def precondition(state, {:call, _, :advance, [at]}), do: at > state.clock

  def precondition(state, {:call, _, :ask, [_, n, _, at]}),
    do: n == state.asked + 1 and at == state.clock + 1000

  def precondition(state, {:call, _, :answer, [who, n]}),
    do: List.keymember?(state.asks[who], n, 0)

  def precondition(state, {:call, _, :late_ask, [k, at]}),
    do: k == state.starters + 1 and at == state.clock + 1000

  def precondition(state, {:call, _, command, [k]})
      when command in [:starter_comes, :late_answer],
      do: is_map_key(state.late, k)

  def precondition(state, {:call, _, :restart, [at]}), do: at == state.clock + 1
  def precondition(state, {:call, _, :finish_while_down, [_, at]}), do: at == state.clock
  def precondition(state, {:call, _, :gone, [session]}), do: Map.has_key?(state.regs, session)

  def precondition(state, {:call, _, :appear, [k, at]}),
    do: k == state.appeared + 1 and at <= state.clock

  def precondition(_state, _call), do: true

  def next_state(state, _result, call), do: elem(step(state, call), 0)

  def postcondition(state, call, deliveries) do
    {_, expected} = step(state, call)

    if deliveries == expected do
      true
    else
      IO.puts("expected #{inspect(expected)}, got #{inspect(deliveries)}")
      false
    end
  end

  # The model's next state and the alerts each phone gets, `session => [thread]`
  # sorted, for one command.
  defp step(state, {:call, _, :register, [session, muted, quiet, n]}) do
    reg = %{muted: muted, quiet: quiet, endpoint: n}
    state = %{state | regs: Map.put(state.regs, session, reg), endpoints: n}
    evaluate(state, [])
  end

  defp step(state, {:call, _, :unregister, [session]}), do: {drop(state, session), %{}}

  defp step(state, {:call, _, :finish, [thread, at]}),
    do: evaluate(%{state | clock: at}, [thread])

  # Its finished turn is no longer what the thread is at.
  defp step(state, {:call, _, :start_turn, [thread]}),
    do: evaluate(%{state | waiting: Map.delete(state.waiting, thread)}, [])

  defp step(state, {:call, _, :advance, [at]}), do: evaluate(%{state | clock: at}, [])

  defp step(state, {:call, _, :ask, [who, n, kinds, at]}) do
    open = Enum.reverse(Enum.with_index(kinds, &{n + &2, &1})) ++ state.asks[who]
    state = %{state | clock: at, asked: n + length(kinds) - 1}
    show(put_in(state.asks[who], open), who)
  end

  defp step(state, {:call, _, :answer, [who, n]}),
    do: show(update_in(state.asks[who], &List.keydelete(&1, n, 0)), who)

  defp step(state, {:call, _, :late_ask, [k, at]}),
    do: evaluate(%{state | clock: at, starters: k, late: Map.put(state.late, k, true)}, [])

  defp step(state, {:call, _, :late_answer, [k]}),
    do: evaluate(%{state | late: Map.delete(state.late, k)}, [])

  defp step(state, {:call, _, :starter_comes, [k]}) do
    {news?, late} = Map.pop!(state.late, k)
    evaluate(%{state | late: late}, [], if(news?, do: ["p#{k}"], else: []))
  end

  # Held alerts are kept beside the registrations, and so are the turns that wait for
  # their threads to stay done; a restart forgets which other MCs it has heard from.
  defp step(state, {:call, _, :restart, [at]}), do: evaluate(started(state, at), [])

  # A turn finished while the service was down is not told. One that waited is: its thread
  # is done when the service looks again.
  defp step(state, {:call, _, :finish_while_down, [_thread, at]}),
    do: evaluate(started(state, at + 1), [])

  # A thread first seen finished is news only if it finished after the service started,
  # and its MC's rows came before.
  defp step(state, {:call, _, :appear, [k, at]}) do
    due = if state.peer_known and at > state.started_at, do: ["n#{k}"], else: []
    evaluate(%{state | appeared: k, peer_known: true}, due)
  end

  # The other MC's rows arrive whole with none among them: its next thread is news.
  defp step(state, {:call, _, :join_empty, []}), do: evaluate(%{state | peer_known: true}, [])

  defp step(state, {:call, _, :gone, [session]}),
    do: {%{state | dead: MapSet.put(state.dead, state.regs[session].endpoint)}, %{}}

  # The core started at `at`: what is open then is no news.
  defp started(state, at) do
    open = for {_who, asks} <- state.asks, {n, _kind} <- asks, do: n

    %{
      state
      | clock: at,
        started_at: at,
        peer_known: false,
        told: MapSet.union(state.told, MapSet.new(open)),
        late: Map.new(state.late, fn {k, _} -> {k, false} end)
    }
  end

  # The newest of what `who` asks the user is told unless it was before. What only the user
  # can give the subagent is told as t1's, whatever t1 is at; a question is the agent's in
  # t1 to answer.
  defp show(state, who) do
    case Enum.find(state.asks[who], fn {_, kind} -> who == @asker or kind != :question end) do
      {n, _kind} ->
        due = if n in state.told, do: [], else: [if(who == @asker, do: who, else: "t1")]
        evaluate(%{state | told: MapSet.put(state.told, n)}, [], due)

      nil ->
        evaluate(state, [])
    end
  end

  # `finished` just did: they wait, and those that have waited long enough are due, with
  # the threads that `asked`.
  defp evaluate(state, finished, asked \\ []) do
    until = state.clock + @stays_done
    waiting = Map.merge(state.waiting, Map.new(finished, &{&1, until}))
    {ripe, waiting} = Map.split_with(waiting, fn {_, until} -> until <= state.clock end)
    due = Map.keys(ripe) ++ asked
    state = %{state | waiting: waiting}

    Enum.reduce(state.regs, {state, %{}}, fn {session, reg}, {state, sent} ->
      mine = Enum.reject(due, &(&1 in reg.muted))
      held = state.held |> Map.get(session, []) |> Enum.reject(&(&1 in reg.muted))

      {send, held} =
        if reg.quiet and quiet?(state.clock), do: {[], held ++ mine}, else: {held ++ mine, []}

      state = %{state | held: Map.put(state.held, session, held)}

      cond do
        send == [] -> {state, sent}
        MapSet.member?(state.dead, reg.endpoint) -> {drop(state, session), sent}
        true -> {state, Map.put(sent, session, Enum.sort(send))}
      end
    end)
  end

  defp drop(state, session),
    do: %{state | regs: Map.delete(state.regs, session), held: Map.delete(state.held, session)}

  defp quiet?(ms) do
    minute = div(rem(ms, :timer.hours(24)), :timer.minutes(1))
    minute >= @quiet["start"] or minute < @quiet["end"]
  end

  # --- commands -------------------------------------------------------------------

  def register(session, muted, quiet, n) do
    observe(fn ->
      {public, _private, auth} = keys(session)

      input = %{
        "endpoint" => endpoint(session, n),
        "keys" => %{
          "p256dh" => Base.url_encode64(public, padding: false),
          "auth" => Base.url_encode64(auth, padding: false)
        },
        "distributor" => "io.heckel.ntfy",
        "liveActivity" => false,
        "mutedThreads" => Enum.map(muted, &key/1),
        "quietHours" => if(quiet, do: @quiet)
      }

      {:ok, %{}} = Push.register(session, input)
    end)
  end

  def unregister(session), do: observe(fn -> {:ok, %{}} = Push.unregister(session) end)

  def finish(thread, at) do
    observe(fn ->
      set_clock(at)
      complete(thread, at)
    end)
  end

  # The thread's next turn starts: its last one is not the end of the work.
  def start_turn(thread) do
    observe(fn ->
      # One under way already goes on.
      if not :ets.member(__MODULE__, {:running, thread}) do
        run = put_run(thread, new_run(), "running", clock(), %{})
        :ets.insert(__MODULE__, {{:running, thread}, run})
      end
    end)
  end

  # `who` stops for requests of `kinds`, the `n`th on, that show in its row together, the
  # last made at `at`.
  def ask(who, n, kinds, at) do
    observe(fn ->
      set_clock(at)
      first = at - length(kinds) + 1
      put_requests(who, Enum.with_index(kinds, &{n + &2, request(who, &1, first + &2)}))
    end)
  end

  def answer(who, n), do: observe(fn -> put_requests(who, [{n, resolved()}]) end)

  # A subagent asks for an approval, and the thread that started it is not here.
  def late_ask(k, at) do
    observe(fn ->
      set_clock(at)
      create_subagent("late#{k}", "p#{k}")
      put_requests("late#{k}", [{"late", request("late#{k}", :approval, at)}])
    end)
  end

  def late_answer(k), do: observe(fn -> put_requests("late#{k}", [{"late", resolved()}]) end)
  def starter_comes(k), do: observe(fn -> create_thread("p#{k}") end)

  defp request(thread, kind, at) do
    fields =
      case kind do
        :approval -> %{"kind" => "command"}
        :secret -> %{"kind" => "user_input", "secret" => %{"label" => "Token"}}
        :question -> %{"kind" => "user_input"}
      end

    Map.merge(fields, %{"threadId" => thread, "status" => "pending", "createdAt" => iso(at)})
  end

  defp resolved, do: %{"status" => "resolved", "resolvedAt" => iso(clock())}

  defp put_requests(thread, requests) do
    patches =
      for {n, fields} <- requests do
        id = "request-#{thread}-#{n}"
        {"runtime-request", id, %{"s" => Map.put(fields, "id", id)}}
      end

    {:ok, _} = HalC2.Streams.commit(thread, :thread, patches)
    :ok = HalC2.Streams.flush_shell(thread)
  end

  def advance(at), do: observe(fn -> set_clock(at) end)

  def restart(at) do
    observe(fn ->
      set_clock(at)
      HalC2.Prop.restart_service(Push)
      HalC2.Prop.restart_service(HalC2Plugins.WebPush)
    end)
  end

  # The turn finishes at `at`, while the service is down; it starts again a moment later.
  def finish_while_down(thread, at) do
    observe(fn ->
      sup = Process.get({HalC2.Prop, :services})
      :ok = Supervisor.terminate_child(sup, Push)
      complete(thread, at)
      set_clock(at + 1)
      {:ok, _} = Supervisor.restart_child(sup, Push)
    end)
  end

  def gone(session) do
    observe(fn ->
      n = :persistent_term.get({__MODULE__, :endpoints})[session]
      :ets.insert(__MODULE__, {{:dead, endpoint(session, n)}})
    end)
  end

  # A thread of another MC shows up in the sidebar for the first time, its turn finished
  # at `at`, as a member's rows reach the service through the shell.
  def appear(k, at) do
    observe(fn ->
      iso = iso(at)

      row = %{
        "id" => "n#{k}",
        "projectId" => "project-1",
        "title" => "N#{k}",
        "latestRunId" => "run-n#{k}",
        "status" => "completed",
        "latestRunCompletedAt" => iso,
        "updatedAt" => iso
      }

      send(Push, {:hal_c2_shell, {:rows, :"pa@prop.invalid", [{"n#{k}", {"thread", row}}]}})
    end)
  end

  # The other MC's rows reach the service whole, and there are none: as the shell sends
  # those of a member that joins with no threads.
  def join_empty,
    do: observe(fn -> send(Push, {:hal_c2_shell, {:rows, :"pa@prop.invalid", []}}) end)

  # Runs `fun`, drains both services, and returns the alerts each phone got meanwhile.
  defp observe(fun) do
    fun.()
    :ok = Push.drain()
    :ok = HalC2Plugins.WebPush.drain()

    for {{:alert, session}, titles} <- :ets.tab2list(__MODULE__),
        into: %{},
        do: {session, Enum.sort(titles)}
  after
    :ets.match_delete(__MODULE__, {{:alert, :_}, :_})
  end

  # The turn under way ends at `at`, or a new one that started and ended then.
  defp complete(thread, at) do
    iso = iso(at)

    case :ets.take(__MODULE__, {:running, thread}) do
      [{_, run}] -> put_run(thread, run, "completed", at, %{"completedAt" => iso})
      [] -> put_run(thread, new_run(), "completed", at, %{"completedAt" => iso})
    end
  end

  defp new_run, do: "run-#{System.unique_integer([:positive])}"

  defp put_run(thread, run, status, at, fields) do
    started = %{
      "id" => run,
      "threadId" => thread,
      "ordinal" => System.unique_integer([:positive, :monotonic]),
      "status" => status,
      "requestedAt" => iso(at),
      "startedAt" => iso(at)
    }

    {:ok, _} =
      HalC2.Streams.commit(thread, :thread, [{"run", run, %{"s" => Map.merge(started, fields)}}])

    :ok = HalC2.Streams.flush_shell(thread)
    run
  end

  defp iso(ms), do: ms |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()

  # --- the phones and the clock ---------------------------------------------------

  defp setup_case(home) do
    if :ets.whereis(__MODULE__) != :undefined, do: :ets.delete(__MODULE__)
    :ets.new(__MODULE__, [:named_table, :public, :set])
    :ets.insert(__MODULE__, {:clock, @start})
    :persistent_term.put({__MODULE__, :endpoints}, %{})

    # The plugin's outside: this clock and these phones, the registrations read
    # from the core and dropped through it, its held alerts in the case's home.
    Application.put_env(:hal_c2, :web_push,
      clock: &clock/0,
      post: &post/3,
      sleep: fn _ -> :ok end,
      subscriptions: &Push.registrations/0,
      drop: &Push.unregister/1,
      held_path: Path.join(home, "held.json")
    )

    for session <- @sessions do
      {public, private} = :crypto.generate_key(:ecdh, :prime256v1)

      :ets.insert(
        __MODULE__,
        {{:keys, session}, {public, private, :crypto.strong_rand_bytes(16)}}
      )
    end
  end

  defp create_threads do
    for thread <- [@asker | @threads], do: create_thread(thread)
    create_subagent(@subagent, "t1")
    :ok = Push.drain()
  end

  defp create_thread(thread) do
    {:ok, _} =
      HalC2.Orchestration.dispatch(%{
        "type" => "thread.create",
        "threadId" => thread,
        "projectId" => "project-1",
        "title" => String.upcase(thread),
        "modelSelection" => %{"instanceId" => "codex", "model" => "gpt-5.4"},
        "runtimeMode" => "full-access",
        "interactionMode" => "default"
      })

    :ok = HalC2.Streams.flush_shell(thread)
  end

  # A subagent at work for `starter`, which need not be here.
  defp create_subagent(thread, starter) do
    create_thread(thread)

    lineage = %{
      "parentThreadId" => starter,
      "rootThreadId" => starter,
      "relationshipToParent" => "subagent"
    }

    {:ok, _} =
      HalC2.Streams.commit(thread, :thread, [
        {"thread", thread, %{"s" => %{"lineage" => lineage}}}
      ])

    put_run(thread, new_run(), "running", clock(), %{})
  end

  defp scratch_home do
    dir = Path.join(System.tmp_dir!(), "hal-c2-push-prop-#{System.unique_integer([:positive])}")
    File.rm_rf!(dir)
    File.mkdir_p!(dir)
    Application.put_env(:hal_c2, :home, dir)
    dir
  end

  defp keys(session), do: :ets.lookup_element(__MODULE__, {:keys, session}, 2)

  defp endpoint(session, n) do
    :persistent_term.put(
      {__MODULE__, :endpoints},
      Map.put(:persistent_term.get({__MODULE__, :endpoints}), session, n)
    )

    "https://phone.invalid/#{session}/#{n}"
  end

  defp key(thread), do: "#{HalC2.Environment.id()}:#{thread}"

  def clock, do: :ets.lookup_element(__MODULE__, :clock, 2)
  defp set_clock(ms), do: :ets.insert(__MODULE__, {:clock, ms})

  # The phone's distributor: a dead endpoint answers 410; a live one takes the message,
  # which the phone decrypts and shows.
  def post(url, body, _urgency) do
    "https://phone.invalid/" <> rest = url
    [session, _n] = String.split(rest, "/")

    if :ets.member(__MODULE__, {:dead, url}) do
      :gone
    else
      {_public, private, auth} = keys(session)
      {:ok, json} = WebPush.decrypt(body, private, auth)
      alert = JSON.decode!(json)["alert"]

      titles =
        if alert["kind"] == "grouped",
          do: String.split(alert["body"], "\n"),
          else: [alert["title"]]

      threads = Enum.map(titles, &String.downcase/1)
      # One alert per phone per command: a second would show as a mismatch.
      unless :ets.insert_new(__MODULE__, {{:alert, session}, threads}),
        do: :ets.insert(__MODULE__, {{:alert, session}, [:twice | threads]})

      :delivered
    end
  end
end
