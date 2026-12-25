defmodule HalC2.ScheduledTaskWebhooksPropTest do
  @moduledoc """
  A webhook task (`HalC2.ScheduledTasks.webhook/2` and `deliver/3`) against a model of
  what it lets through. One task, saved and resaved with or without a signature (its
  secret sent or left as stored), a filter, a duplicate key and turned on or off, takes
  requests that match, that its filter turns away, and that carry a forged signature,
  while the clock moves, the service restarts, the MC's automatic actions are turned
  off and on, its URL is given a new token and the task is deleted and made again, and
  edited by a client that sends back the schedule it read, sends none, sends a timed
  one in its place, or replaces the webhook with a timed one on purpose.

  The promises modelled: a request is checked in order — a wrong token or no task is
  not found, a bad signature is refused (401), a filtered one and one for a paused task
  and every request while the MC runs nothing on its own are ignored as paused, more
  than 60 that passed the checks in a minute are refused (429), one whose duplicate key
  was seen in the last 7 days is ignored as a duplicate (and counts toward the 60), and
  one with a new key while the task holds its most keys (2 here, 2000 in the MC) is
  refused (429, counted too) rather than forgetting a key early; anything else runs
  the task once, and one that would run it while its last request still runs is
  turned away as busy (503, counted too). The log keeps the last 50
  accepted and the last 20 ignored, at most 10 ignored written a minute. Each entry
  written tells the watchers, so an open editor lists it as it happens (#2849), and a
  request turned away past the minute's 10 tells nothing. A restart
  forgets the minute's counts and keeps the log and the keys; a delivery whose run was
  in flight shows as failed after it, its key still held. While the tasks file cannot be
  written (`unsaved/1`) a request with a new duplicate key is refused (500, counted
  toward the 60) with no run, no entry and its key not seen, so its retry runs once the
  file can be written; one that carries no key runs as ever. A new token turns the
  old one away at once, for a request already past the URL check too, and no request on
  any URL the task had before is ever let in again; the new token tells the task's
  watchers, with nothing of the URL, and is answered even while the scheduler that
  tells them is down. A rotation asked against a URL the task no longer has (rotated
  since, or the task made again under its id) is refused and changes nothing. A client's edit that sends the schedule as read, or none, keeps
  the trigger, its signature, filter, duplicate key and URL; one that sends a timed
  schedule without saying it replaces the webhook is refused and changes nothing; one
  that says so takes the URL and the secret away. A task that becomes a webhook again
  gets a URL it never had before, and a signature with no secret is refused unless the
  webhook it stays keeps one. A task deleted and made again under the same id has a
  new URL and starts with nothing counted, logged or seen. While the MC advertises a
  valid address for its webhooks (`webhookBaseUrl`, set, changed and cleared as the
  rest goes on) the URL it answers with after a save or a rotation is that address
  before the path, and with none or an invalid one it answers with the path alone
  (#2872).

  Runs go to a fake that reports each firing to the test and returns at once, and
  each command waits for a started run to be recorded, so no request finds the task
  still running but the second of a `busy` pair, sent while the first one's run is
  held. The clock is the model's.
  """

  use ExUnit.Case, async: false
  use PropCheck
  use PropCheck.StateM

  alias HalC2.ScheduledTasks
  alias HalC2.ScheduledTasks.Webhook

  @moduletag timeout: :infinity

  @id "hook"
  @secret "s3cret"
  @minute 60_000
  @key_ms 7 * 86_400_000
  @start ~U[2026-06-01 00:00:00.000Z]
  @clock {__MODULE__, :clock}
  @token {__MODULE__, :token}
  @hang {__MODULE__, :hang}
  @tokens {__MODULE__, :tokens}
  @told {__MODULE__, :told}
  @keys 2
  # Webhook addresses a user may save (`webhookBaseUrl`), and the address before the
  # path each gives, nil when none.
  @addresses %{
    :unset => nil,
    "https://hooks.example.com/hal/" => "https://hooks.example.com/hal",
    " http://10.0.0.5:3780 " => "http://10.0.0.5:3780",
    "hooks.example.com" => nil,
    "https://user:pass@hooks.example.com" => nil,
    "https://hooks.example.com/?x=1" => nil,
    "https://hooks.example.com:65536" => nil,
    "https://hooks.example.com/a\nb" => nil,
    "https://@hooks.example.com" => nil
  }

  property "a webhook task lets through what it promises, across restarts",
    numtests: HalC2.Prop.numtests(60),
    max_size: 30 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        HalC2.Prop.explain(
          fn ->
            setup()
            {history, state, result} = run_commands(__MODULE__, cmds)
            teardown()

            (result == :ok)
            |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
            |> aggregate(command_names(cmds))
          end,
          fn -> %{cmds: cmds} end
        )
      end
    end
  end

  defp setup do
    home = HalC2.Prop.scratch_home("scheduled-task-webhooks")
    :persistent_term.put(@clock, DateTime.to_unix(@start, :millisecond))
    Process.delete(@token)
    Process.put(@tokens, [])
    Application.put_env(:hal_c2, :scheduled_tasks_webhook_keys, @keys)

    Application.put_env(:hal_c2, :scheduled_tasks_clock, fn ->
      DateTime.from_unix!(:persistent_term.get(@clock), :millisecond)
    end)

    test = self()

    :persistent_term.put(@hang, false)

    # Returns at once, or, while `@hang` is set, reports its process and waits to be
    # released, or killed, a run the service stops during.
    Application.put_env(:hal_c2, :scheduled_tasks_fire, fn _record, _key ->
      send(test, :fired)

      if :persistent_term.get(@hang) do
        send(test, {:hung, self()})

        receive do
          :release -> :ok
        end
      end

      {:ok, %{}}
    end)

    HalC2.Prop.start_services([
      HalC2.Heir,
      HalC2.Settings,
      {HalC2.Store, path: Path.join(home, "hal-c2.sqlite")},
      HalC2.Streams,
      ScheduledTasks,
      HalC2.Flows.Supervisor
    ])

    {:ok, _} = ScheduledTasks.subscribe(self())
  end

  defp teardown do
    HalC2.Prop.stop_services()
    :persistent_term.erase(@clock)
    :persistent_term.erase(@hang)
    Application.delete_env(:hal_c2, :scheduled_tasks_clock)
    Application.delete_env(:hal_c2, :scheduled_tasks_fire)
    Application.delete_env(:hal_c2, :scheduled_tasks_webhook_keys)
    Application.delete_env(:hal_c2, :auto_actions)
  end

  # --- model ------------------------------------------------------------------

  # task: nil, or what it was saved with (signed, filtered, replay, enabled) and whether
  # it is still a webhook (webhook), not replaced by a timed schedule.
  # secret: whether a signing secret is stored. auto: whether the MC runs tasks itself.
  # hits: when requests passed the checks this minute (kept in memory).
  # logged: when ignored requests were written this minute (kept in memory).
  # keys: duplicate key => when it was seen. accepted: the accepted log's run statuses,
  # newest first (≤ 50).
  # ignored: the ignored log's outcomes, newest first (≤ 20).
  # running: whether a request's run is in flight (only within `busy`).
  # base: the address the MC advertises for its webhooks, nil when none is valid.
  def initial_state do
    %{
      base: nil,
      now: DateTime.to_unix(@start, :millisecond),
      task: nil,
      hits: [],
      logged: [],
      keys: %{},
      secret: false,
      auto: true,
      accepted: [],
      ignored: [],
      running: false
    }
  end

  def command(state) do
    save =
      {:call, __MODULE__, :save,
       [oneof([false, true, :kept]), bool(), bool(), frequency([{4, true}, {1, false}])]}

    auto = {:call, __MODULE__, :auto, [frequency([{3, true}, {1, false}])]}
    advertise = {:call, __MODULE__, :advertise, [oneof(Map.keys(@addresses))]}

    cond do
      state.task == nil ->
        frequency([
          {5, save},
          {1, {:call, __MODULE__, :advance, [advance()]}},
          {1, auto},
          {1, advertise}
        ])

      not state.task.webhook ->
        frequency([{5, save}, {1, auto}, {1, advertise}, {1, {:call, __MODULE__, :delete, []}}])

      true ->
        webhook_commands(save, auto, advertise)
    end
  end

  defp webhook_commands(save, auto, advertise) do
    frequency([
      {2, save},
      {1, auto},
      {1, advertise},
      {2, {:call, __MODULE__, :edit, [oneof([:as_read, :omitted, :timed, :replace])]}},
      {10, {:call, __MODULE__, :deliver, [oneof([:match, :miss, :forged]), key()]}},
      {2, {:call, __MODULE__, :busy, [key(), key()]}},
      {1, {:call, __MODULE__, :burst, []}},
      {3, {:call, __MODULE__, :advance, [advance()]}},
      {2, {:call, __MODULE__, :restart, []}},
      {1, {:call, __MODULE__, :stopped, [key()]}},
      {3, {:call, __MODULE__, :unsaved, [key()]}},
      {1,
       {:call, __MODULE__, :rotate,
        [oneof([:current, :stale]), frequency([{3, :up}, {1, :down}])]}},
      {1, {:call, __MODULE__, :delete, []}}
    ])
  end

  defp key, do: oneof(["k1", "k2", "k3"])
  defp advance, do: oneof([1_000, 30_000, 61_000, 8 * 86_400_000])

  def precondition(_state, {:call, _, :save, _}), do: true
  def precondition(_state, {:call, _, :advance, _}), do: true
  def precondition(_state, {:call, _, :auto, _}), do: true
  def precondition(_state, {:call, _, :advertise, _}), do: true
  def precondition(%{task: task}, {:call, _, :delete, _}), do: task != nil
  def precondition(state, _call), do: webhook?(state)

  def next_state(state, _result, {:call, _, :save, [signed, filtered, replay, enabled]}) do
    if refused_save?(state, signed) do
      state
    else
      %{
        state
        | task: %{
            signed: signed != false,
            filtered: filtered,
            replay: replay,
            enabled: enabled,
            webhook: true
          },
          # A secret sent is kept, one left out stays as stored while the task stays a
          # webhook; one that becomes a webhook starts with none.
          secret: signed != false or (webhook?(state) and state.secret)
      }
    end
  end

  def next_state(state, _result, {:call, _, :auto, [on]}), do: %{state | auto: on}

  def next_state(state, _result, {:call, _, :advertise, [address]}),
    do: %{state | base: @addresses[address]}

  def next_state(state, _result, {:call, _, :edit, [:replace]}),
    do: %{state | task: %{state.task | webhook: false}, secret: false}

  def next_state(state, _result, {:call, _, :deliver, [kind, key]}),
    do: elem(delivered(state, kind, key), 0)

  def next_state(state, _result, {:call, _, :busy, [first, second]}),
    do: elem(busy_model(state, first, second), 0)

  def next_state(state, _result, {:call, _, :burst, []}), do: burst_model(state)
  def next_state(state, _result, {:call, _, :advance, [ms]}), do: %{state | now: state.now + ms}
  def next_state(state, _result, {:call, _, :restart, []}), do: %{state | hits: [], logged: []}

  def next_state(state, _result, {:call, _, :stopped, [key]}),
    do: elem(stopped_model(state, key), 0)

  def next_state(state, _result, {:call, _, :unsaved, [key]}),
    do: elem(unsaved_model(state, key), 0)

  # A rotation with the scheduler down restarts it, which forgets the minute's counts.
  def next_state(state, _result, {:call, _, :rotate, [_seen, :down]}),
    do: %{state | hits: [], logged: []}

  def next_state(state, _result, {:call, _, :rotate, _}), do: state
  def next_state(state, _result, {:call, _, :edit, _}), do: state

  def next_state(state, _result, {:call, _, :delete, []}),
    do: %{initial_state() | now: state.now, auto: state.auto, base: state.base}

  # Watchers are told when the request wrote an entry, and only then; no URL the task
  # had before gets in.
  def postcondition(state, {:call, _, :deliver, [kind, key]}, {outcome, fired, log, told, old}) do
    {next, expected} = delivered(state, kind, key)

    outcome == expected and fired == if(expected == :accepted, do: 1, else: 0) and
      log == log_of(next) and told == written?(state, next, expected) and
      Enum.all?(old, &(&1 == :not_found))
  end

  # The second request comes while the first one's run is held, and tells watchers as
  # the one above does.
  def postcondition(state, {:call, _, :busy, [first, second]}, {outcomes, fired, log, told}) do
    {next, [expected_first, expected_second], during, after_second} =
      busy_model(state, first, second)

    outcomes == [expected_first, expected_second] and
      fired == Enum.count(outcomes, &(&1 == :accepted)) and log == log_of(next) and
      told == written?(during, after_second, expected_second)
  end

  def postcondition(state, {:call, _, :burst, []}, {outcomes, fired, log}) do
    {next, expected} = burst_outcomes(state)

    outcomes == expected and fired == Enum.count(expected, &(&1 == :accepted)) and
      log == log_of(next)
  end

  def postcondition(state, {:call, _, :restart, []}, log), do: log == log_of(state)

  def postcondition(state, {:call, _, :stopped, [key]}, {outcome, log}) do
    {next, expected} = stopped_model(state, key)
    outcome == expected and log == log_of(next)
  end

  def postcondition(state, {:call, _, :unsaved, [key]}, {outcomes, fired, log}) do
    {next, expected} = unsaved_model(state, key)

    outcomes == expected and fired == Enum.count(expected, &(&1 == :accepted)) and
      log == log_of(next)
  end

  # Asked against the URL shown: the old token is turned away, a request that passed the
  # URL check with it before the rotation too, and the new one is not. Watchers were
  # told (unless the scheduler was down), and what they were told carries no token the
  # task ever had. Asked against a URL the task no longer has: refused and the current URL
  # still works. (Whether it told anyone is not checked: a run an earlier command killed
  # may tell watchers at any moment.)
  def postcondition(state, {:call, _, :rotate, [:current, scheduler]}, result) do
    match?({:rotated, :not_found, :not_found, :ok, _, _}, result) and
      elem(result, 4) in if(scheduler == :up, do: [:clean], else: [:clean, :untold]) and
      elem(result, 5) == state.base
  end

  def postcondition(_state, {:call, _, :rotate, [:stale, _]}, result),
    do: match?({:refused, :ok, told} when told != :leaked, result)

  # The deleted task's URL is gone. One made again under its id starts empty: the model
  # forgets everything, so anything the service kept shows in the next request's answer.
  def postcondition(_state, {:call, _, :delete, []}, old), do: old == :not_found

  # A save keeps the URL of a task that is a webhook already and gives any other one a
  # URL never seen before. A signature with no secret is refused unless one is stored.
  def postcondition(state, {:call, _, :save, [signed | _]}, result) do
    cond do
      refused_save?(state, signed) -> result == :refused
      webhook?(state) -> result == {:ok, :same, state.base}
      true -> result == {:ok, :fresh, state.base}
    end
  end

  # Saved unless it sent a timed schedule without saying it replaces the webhook; the
  # URL runs the task unless the webhook was replaced. The deliveries after it check the
  # rest is kept.
  def postcondition(_state, {:call, _, :edit, [kind]}, result),
    do: result == {kind != :timed, kind != :replace}

  def postcondition(_state, _call, _result), do: true

  defp webhook?(state), do: state.task != nil and state.task.webhook

  defp refused_save?(state, signed),
    do: signed == :kept and not (webhook?(state) and state.secret)

  # What one request does to the model, and its outcome.
  defp delivered(state, kind, key) do
    task = state.task
    now = state.now
    hits = recent(state.hits, now)
    keys = Map.filter(state.keys, fn {_, seen} -> now - seen < @key_ms end)
    state = %{state | hits: hits, keys: keys}

    cond do
      task.signed and kind == :forged ->
        {ignore(state, "rejected"), :unauthorized}

      task.filtered and kind == :miss ->
        {ignore(state, "filtered"), :filtered}

      not task.enabled ->
        {ignore(state, "paused"), :paused}

      not state.auto ->
        {ignore(state, "paused"), :paused}

      length(hits) >= 60 ->
        {ignore(state, "rateLimited"), :rate_limited}

      task.replay and Map.has_key?(keys, key) ->
        {ignore(%{state | hits: [now | hits]}, "duplicate"), :duplicate}

      task.replay and map_size(keys) >= @keys ->
        {ignore(%{state | hits: [now | hits]}, "rateLimited"), :rate_limited}

      state.running ->
        {ignore(%{state | hits: [now | hits]}, "busy"), :busy}

      true ->
        keys = if task.replay, do: Map.put(keys, key, now), else: keys

        accepted = Enum.take(["succeeded" | state.accepted], 50)
        {%{state | hits: [now | hits], keys: keys, accepted: accepted}, :accepted}
    end
  end

  # Whether a request that took the model from `state` to `next` wrote a log entry.
  defp written?(_state, _next, :accepted), do: true

  defp written?(state, next, _outcome),
    do: length(next.logged) > length(recent(state.logged, state.now))

  # Two matching requests in one instant, the second while the first's run (if it
  # started one) is still in flight; that run then ends. Also gives the model just
  # before and after the second, to say whether it wrote an entry.
  defp busy_model(state, first, second) do
    {after_first, expected_first} = delivered(state, :match, first)
    during = %{after_first | running: expected_first == :accepted}
    {after_second, expected_second} = delivered(during, :match, second)

    {%{after_second | running: false}, [expected_first, expected_second], during, after_second}
  end

  # Writes an ignored entry when fewer than 10 were written this minute.
  defp ignore(state, outcome) do
    logged = recent(state.logged, state.now)

    if length(logged) >= 10,
      do: %{state | logged: logged},
      else: %{
        state
        | logged: [state.now | logged],
          ignored: Enum.take([outcome | state.ignored], 20)
      }
  end

  # A burst: 61 matching requests in one instant, sharing one duplicate key.
  defp burst_outcomes(state) do
    Enum.map_reduce(1..61, state, fn _, state ->
      {next, outcome} = delivered(state, :match, "burst")
      {outcome, next}
    end)
    |> then(fn {outcomes, state} -> {state, outcomes} end)
  end

  defp burst_model(state), do: elem(burst_outcomes(state), 0)

  # A matching request whose run is in flight when the service restarts: accepted, it
  # is logged failed, and its key stays seen.
  defp stopped_model(state, key) do
    {next, outcome} = delivered(state, :match, key)

    next =
      if outcome == :accepted,
        do: %{next | accepted: ["failed" | tl(next.accepted)]},
        else: next

    {%{next | hits: [], logged: []}, outcome}
  end

  # Two matching requests with one key while the file cannot be written: the first finds
  # it out, the second comes with that known.
  defp unsaved_model(state, key) do
    Enum.reduce(1..2, {state, []}, fn _, {state, outcomes} ->
      {next, outcome} = delivered(state, :match, key)

      if outcome == :accepted and state.task.replay,
        do: {%{state | hits: next.hits}, outcomes ++ [:unsaved]},
        else: {next, outcomes ++ [outcome]}
    end)
  end

  defp recent(times, now), do: Enum.filter(times, &(now - &1 < @minute))

  defp log_of(state), do: {state.accepted, state.ignored}

  # --- the service -------------------------------------------------------------

  # A save with no signature, one with its secret, or one leaving the secret as stored
  # (`:kept`). `{:ok, :same | :fresh | :reused, base}` says whether the URL's token is the one
  # before the save, one never seen, or an older one; `:refused` when it is not saved.
  def save(signed, filtered, replay, enabled) do
    flush()

    signature = %{"header" => "X-Hub-Signature-256", "encoding" => "hex", "prefix" => "sha256="}

    schedule = %{
      "type" => "webhook",
      "signature" =>
        case signed do
          true -> Map.put(signature, "secret", @secret)
          :kept -> signature
          false -> nil
        end,
      "filters" =>
        if(filtered,
          do: [%{"path" => "body.action", "op" => "equals", "value" => "opened"}],
          else: []
        ),
      "dedupe" => if(replay, do: %{"replayKey" => "{{headers.x-request-id}}"}, else: %{})
    }

    result =
      ScheduledTasks.upsert(%{
        "id" => @id,
        "title" => "Hook",
        "prompt" => "Triage {{body.action}}",
        "enabled" => enabled,
        "schedule" => schedule,
        "projectId" => "p1",
        "threadId" => nil
      })

    with {:ok, _} <- result,
         {:ok, %{"path" => path} = answer} <- ScheduledTasks.webhook_url(%{"id" => @id}) do
      old = Process.get(@token)
      new = path |> String.split("/") |> List.last()
      seen = Process.get(@tokens)
      Process.put(@token, new)
      Process.put(@tokens, [new | seen])

      cond do
        new == old -> {:ok, :same, shown_base(answer)}
        new in seen -> {:ok, :reused, shown_base(answer)}
        true -> {:ok, :fresh, shown_base(answer)}
      end
    else
      {:error, _} -> :refused
      other -> other
    end
  end

  def auto(on) do
    Application.put_env(:hal_c2, :auto_actions, on)
    :ok
  end

  # The MC's webhook address as a user saves it, or none.
  def advertise(:unset), do: HalC2.Settings.update(&Map.delete(&1, "webhookBaseUrl"))
  def advertise(address), do: HalC2.Settings.update(&Map.put(&1, "webhookBaseUrl", address))

  # The address before the path in a URL answer, nil when it has none, or what it
  # carries when that does not end in the path.
  defp shown_base(%{"path" => path, "url" => url}) do
    if String.ends_with?(url, path), do: String.replace_suffix(url, path, ""), else: {:url, url}
  end

  defp shown_base(_answer), do: nil

  # A client's edit of the task as it lists it: a new title, and the schedule as read,
  # none, the daily one a client without webhook forms would show, or a daily one that
  # says it replaces the webhook.
  def edit(kind) do
    flush()
    {:ok, %{"tasks" => [task]}} = ScheduledTasks.list()

    input = %{
      "id" => @id,
      "requireExisting" => true,
      "title" => "Renamed",
      "prompt" => task["prompt"],
      "enabled" => task["enabled"],
      "projectId" => "p1",
      "threadId" => nil
    }

    input =
      case kind do
        :as_read -> Map.put(input, "schedule", task["schedule"])
        :omitted -> input
        :timed -> Map.put(input, "schedule", %{"type" => "fixed_time", "timeOfDay" => "09:00"})
        :replace -> Map.merge(input, %{"schedule" => daily(), "replaceWebhook" => true})
      end

    saved = match?({:ok, _}, ScheduledTasks.upsert(input))
    {saved, match?({:ok, _}, ScheduledTasks.webhook(@id, Process.get(@token)))}
  end

  # The request, then one on each URL the task had before, none of which may get in.
  def deliver(kind, key) do
    flush()
    outcome = request(kind, key)
    told = told?()
    {outcome, fired(), log(), told, old_requests()}
  end

  # A matching request whose run is held, then a second one while it runs; the
  # first's run is then let go.
  def busy(first, second) do
    flush()
    :persistent_term.put(@hang, true)
    outcome = request(:match, first, false)

    run =
      if outcome == :accepted do
        receive do
          {:hung, pid} -> pid
        after
          5_000 -> nil
        end
      end

    :persistent_term.put(@hang, false)
    # The first request's telling is in the mailbox before its answer.
    flush()
    # Runs only when the first did not, and is waited for like any other.
    second_outcome = request(:match, second)
    told = told?()

    if run do
      send(run, :release)
      settle()
    end

    {[outcome, second_outcome], fired(), log(), told}
  end

  def burst do
    flush()
    outcomes = for _ <- 1..61, do: request(:match, "burst")
    {outcomes, fired(), log()}
  end

  def advance(ms) do
    :persistent_term.put(@clock, :persistent_term.get(@clock) + ms)
    :ok
  end

  def restart do
    sup = Process.get({HalC2.Prop, :services})
    :ok = Supervisor.terminate_child(sup, ScheduledTasks)
    {:ok, _} = Supervisor.restart_child(sup, ScheduledTasks)
    {:ok, _} = ScheduledTasks.subscribe(self())
    log()
  end

  # A matching request whose run hangs, then a restart while it is in flight.
  def stopped(key) do
    flush()
    :persistent_term.put(@hang, true)
    outcome = request(:match, key, false)

    run =
      if outcome == :accepted do
        receive do
          {:hung, pid} -> pid
        after
          5_000 -> nil
        end
      end

    log = restart()
    if run, do: Process.exit(run, :kill)
    :persistent_term.put(@hang, false)
    fired()
    {outcome, log}
  end

  # The same matching request twice while a directory is in the way of the tasks file,
  # which is then writable again, and written.
  def unsaved(key) do
    flush()
    in_the_way = Path.join(HalC2.Paths.data_dir(), "scheduled-tasks.json.tmp")
    File.mkdir!(in_the_way)
    outcomes = for _ <- 1..2, do: request(:match, key)
    File.rmdir!(in_the_way)
    send(ScheduledTasks, :tick)
    :sys.get_state(ScheduledTasks)
    {outcomes, fired(), log()}
  end

  # A rotation asked against the URL the client was shown: the current one, or the
  # last one the task had before it (one never seen when it had none), with the
  # scheduler up or stopped across the call.
  def rotate(seen, scheduler) do
    flush()
    old = Process.get(@token)

    shown =
      if seen == :current,
        do: old,
        else: Enum.find(Process.get(@tokens), "never-#{old}", &(&1 != old))

    sup = Process.get({HalC2.Prop, :services})
    if scheduler == :down, do: :ok = Supervisor.terminate_child(sup, ScheduledTasks)
    answer = ScheduledTasks.rotate_webhook_token(%{"id" => @id, "path" => path(shown)})

    if scheduler == :down do
      {:ok, _} = Supervisor.restart_child(sup, ScheduledTasks)
      {:ok, _} = ScheduledTasks.subscribe(self())
    end

    # The telling is cast after the rotation; a call after it finds it sent.
    {:ok, _} = ScheduledTasks.list()

    case answer do
      {:ok, %{"path" => path} = rotated} ->
        new = path |> String.split("/") |> List.last()
        Process.put(@token, new)
        Process.put(@tokens, [new | Process.get(@tokens)])
        told = told(Process.get(@tokens))

        {:rotated, ScheduledTasks.webhook(@id, old),
         ScheduledTasks.deliver(@id, old, signed_request()),
         if(match?({:ok, _}, ScheduledTasks.webhook(@id, new)), do: :ok, else: :error), told,
         shown_base(rotated)}

      {:error, _} ->
        still = if match?({:ok, _}, ScheduledTasks.webhook(@id, old)), do: :ok, else: :error
        {:refused, still, told(Process.get(@tokens))}
    end
  end

  defp path(token), do: "/hooks/scheduled-tasks/#{@id}/#{token}"

  # `:clean` when a notification is waiting and none carries a token; `:untold` when
  # none came, `:leaked` when one carries a token.
  defp told(tokens, seen \\ false) do
    receive do
      {:hal_c2_scheduled_tasks, _, tasks} ->
        text = inspect(tasks)
        if Enum.any?(tokens, &String.contains?(text, &1)), do: :leaked, else: told(tokens, true)
    after
      0 -> if seen, do: :clean, else: :untold
    end
  end

  # A matching, signed request on each token the task's URL had before the current one.
  defp old_requests do
    current = Process.get(@token)

    for token <- Process.get(@tokens), token != current do
      ScheduledTasks.deliver(@id, token, signed_request())
    end
  end

  def delete do
    old = Process.get(@token)
    {:ok, _} = ScheduledTasks.delete(%{"id" => @id})
    ScheduledTasks.webhook(@id, old)
  end

  # One request to the task's URL, as the endpoint makes it, and its outcome once a
  # run it started is recorded.
  defp request(kind, key, settle? \\ true) do
    case ScheduledTasks.deliver(@id, Process.get(@token), signed_request(kind, key)) do
      {:accepted, _} ->
        if settle?, do: settle()
        :accepted

      {:ignored, "filtered", _} ->
        :filtered

      {:ignored, "paused", _} ->
        :paused

      {:ignored, "duplicate", _} ->
        :duplicate

      {:refused, 401, _} ->
        :unauthorized

      {:refused, 429, _} ->
        :rate_limited

      {:refused, 503, _} ->
        :busy

      {:refused, 500, _} ->
        :unsaved

      other ->
        other
    end
  end

  defp signed_request(kind \\ :match, key \\ "stale") do
    body = JSON.encode!(%{"action" => if(kind == :miss, do: "closed", else: "opened")})
    mac = :crypto.mac(:hmac, :sha256, if(kind == :forged, do: "wrong", else: @secret), body)

    headers = [
      {"x-request-id", key},
      {"x-hub-signature-256", "sha256=" <> Base.encode16(mac, case: :lower)}
    ]

    Webhook.request(headers, "", body)
  end

  defp daily, do: %{"type" => "fixed_time", "timeOfDay" => "09:00"}

  # The task's log: the accepted runs' statuses and the ignored outcomes, newest first.
  defp log do
    {:ok, %{"deliveries" => deliveries}} = ScheduledTasks.webhook_deliveries(%{"id" => @id})
    {accepted, ignored} = Enum.split_with(deliveries, &(&1["outcome"] == "accepted"))
    {Enum.map(accepted, & &1["status"]), Enum.map(ignored, & &1["outcome"])}
  end

  defp fired(n \\ 0) do
    receive do
      :fired -> fired(n + 1)
    after
      0 -> n
    end
  end

  # Whether the watchers were told since the last `flush/0`: a telling is sent before
  # the request's answer, so it is in the mailbox by the time the answer comes, unless
  # `settle/0` took it.
  defp told? do
    receive do
      {:hal_c2_scheduled_tasks, _, _} ->
        flush()
        true
    after
      0 -> Process.delete(@told) == true
    end
  end

  # Waits, on the service's own notifications, until no run is in flight.
  defp settle do
    {:ok, %{"tasks" => tasks}} = ScheduledTasks.list()

    if Enum.any?(tasks, &(&1["lastRunStatus"] == "running")) do
      receive do
        {:hal_c2_scheduled_tasks, _node, _tasks} ->
          Process.put(@told, true)
          settle()
      after
        5_000 -> :timeout
      end
    else
      :ok
    end
  end

  defp flush do
    Process.delete(@told)

    receive do
      {:hal_c2_scheduled_tasks, _, _} -> flush()
    after
      0 -> :ok
    end
  end
end
