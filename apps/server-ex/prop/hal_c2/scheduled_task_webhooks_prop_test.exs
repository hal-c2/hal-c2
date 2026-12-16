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
  the task once. The log keeps the last 50
  accepted and the last 20 ignored, at most 10 ignored written a minute. A restart
  forgets the minute's counts and keeps the log and the keys; a delivery whose run was
  in flight shows as failed after it, its key still held. A new token turns the
  old one away at once, for a request already past the URL check too, and no request on
  any URL the task had before is ever let in again; the new token tells the task's
  watchers, with nothing of the URL. A client's edit that sends the schedule as read, or none, keeps
  the trigger, its signature, filter, duplicate key and URL; one that sends a timed
  schedule without saying it replaces the webhook is refused and changes nothing; one
  that says so takes the URL and the secret away. A task that becomes a webhook again
  gets a URL it never had before, and a signature with no secret is refused unless the
  webhook it stays keeps one. A task deleted and made again under the same id has a
  new URL and starts with nothing counted, logged or seen.

  Runs go to a fake that reports each firing to the test and returns at once, and
  each command waits for a started run to be recorded, so no request finds the task
  still running. The clock is the model's.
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
  @keys 2

  property "a webhook task lets through what it promises, across restarts",
    numtests: HalC2.Prop.numtests(60),
    max_size: 30 do
    forall cmds <- commands(__MODULE__) do
      trap_exit do
        setup()
        {history, state, result} = run_commands(__MODULE__, cmds)
        teardown()

        (result == :ok)
        |> when_fail(IO.puts(HalC2.Prop.report(cmds, history, state, result)))
        |> aggregate(command_names(cmds))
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
    # killed, a run the service stops during.
    Application.put_env(:hal_c2, :scheduled_tasks_fire, fn _record, _key ->
      send(test, :fired)

      if :persistent_term.get(@hang) do
        send(test, {:hung, self()})

        receive do
          :never -> :ok
        end
      end

      {:ok, %{}}
    end)

    HalC2.Prop.start_services([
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
  def initial_state do
    %{
      now: DateTime.to_unix(@start, :millisecond),
      task: nil,
      hits: [],
      logged: [],
      keys: %{},
      secret: false,
      auto: true,
      accepted: [],
      ignored: []
    }
  end

  def command(state) do
    save =
      {:call, __MODULE__, :save,
       [oneof([false, true, :kept]), bool(), bool(), frequency([{4, true}, {1, false}])]}

    auto = {:call, __MODULE__, :auto, [frequency([{3, true}, {1, false}])]}

    cond do
      state.task == nil ->
        frequency([{5, save}, {1, {:call, __MODULE__, :advance, [advance()]}}, {1, auto}])

      not state.task.webhook ->
        frequency([{5, save}, {1, auto}, {1, {:call, __MODULE__, :delete, []}}])

      true ->
        webhook_commands(save, auto)
    end
  end

  defp webhook_commands(save, auto) do
    frequency([
      {2, save},
      {1, auto},
      {2, {:call, __MODULE__, :edit, [oneof([:as_read, :omitted, :timed, :replace])]}},
      {10, {:call, __MODULE__, :deliver, [oneof([:match, :miss, :forged]), key()]}},
      {1, {:call, __MODULE__, :burst, []}},
      {3, {:call, __MODULE__, :advance, [advance()]}},
      {2, {:call, __MODULE__, :restart, []}},
      {1, {:call, __MODULE__, :stopped, [key()]}},
      {1, {:call, __MODULE__, :rotate, []}},
      {1, {:call, __MODULE__, :delete, []}}
    ])
  end

  defp key, do: oneof(["k1", "k2", "k3"])
  defp advance, do: oneof([1_000, 30_000, 61_000, 8 * 86_400_000])

  def precondition(_state, {:call, _, :save, _}), do: true
  def precondition(_state, {:call, _, :advance, _}), do: true
  def precondition(_state, {:call, _, :auto, _}), do: true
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

  def next_state(state, _result, {:call, _, :edit, [:replace]}),
    do: %{state | task: %{state.task | webhook: false}, secret: false}

  def next_state(state, _result, {:call, _, :deliver, [kind, key]}),
    do: elem(delivered(state, kind, key), 0)

  def next_state(state, _result, {:call, _, :burst, []}), do: burst_model(state)
  def next_state(state, _result, {:call, _, :advance, [ms]}), do: %{state | now: state.now + ms}
  def next_state(state, _result, {:call, _, :restart, []}), do: %{state | hits: [], logged: []}

  def next_state(state, _result, {:call, _, :stopped, [key]}),
    do: elem(stopped_model(state, key), 0)

  def next_state(state, _result, {:call, _, :rotate, []}), do: state
  def next_state(state, _result, {:call, _, :edit, _}), do: state

  def next_state(state, _result, {:call, _, :delete, []}),
    do: %{initial_state() | now: state.now, auto: state.auto}

  def postcondition(state, {:call, _, :deliver, [kind, key]}, {outcome, fired, log, old}) do
    {next, expected} = delivered(state, kind, key)

    outcome == expected and fired == if(expected == :accepted, do: 1, else: 0) and
      log == log_of(next) and Enum.all?(old, &(&1 == :not_found))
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

  # The old token is turned away, a request that passed the URL check with it before
  # the rotation too, and the new one is not. Watchers were told, and what they were
  # told carries no token the task ever had.
  def postcondition(_state, {:call, _, :rotate, []}, {old, stale, new, told}),
    do: old == :not_found and stale == :not_found and new == :ok and told == :clean

  # The deleted task's URL is gone. One made again under its id starts empty: the model
  # forgets everything, so anything the service kept shows in the next request's answer.
  def postcondition(_state, {:call, _, :delete, []}, old), do: old == :not_found

  # A save keeps the URL of a task that is a webhook already and gives any other one a
  # URL never seen before. A signature with no secret is refused unless one is stored.
  def postcondition(state, {:call, _, :save, [signed | _]}, result) do
    cond do
      refused_save?(state, signed) -> result == :refused
      webhook?(state) -> result == {:ok, :same}
      true -> result == {:ok, :fresh}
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

      true ->
        keys = if task.replay, do: Map.put(keys, key, now), else: keys

        accepted = Enum.take(["succeeded" | state.accepted], 50)
        {%{state | hits: [now | hits], keys: keys, accepted: accepted}, :accepted}
    end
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

  defp recent(times, now), do: Enum.filter(times, &(now - &1 < @minute))

  defp log_of(state), do: {state.accepted, state.ignored}

  # --- the service -------------------------------------------------------------

  # A save with no signature, one with its secret, or one leaving the secret as stored
  # (`:kept`). `{:ok, :same | :fresh | :reused}` says whether the URL's token is the one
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
         {:ok, %{"path" => path}} <- ScheduledTasks.webhook_url(%{"id" => @id}) do
      old = Process.get(@token)
      new = path |> String.split("/") |> List.last()
      seen = Process.get(@tokens)
      Process.put(@token, new)
      Process.put(@tokens, [new | seen])

      cond do
        new == old -> {:ok, :same}
        new in seen -> {:ok, :reused}
        true -> {:ok, :fresh}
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
    {outcome, fired(), log(), old_requests()}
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

  def rotate do
    flush()
    old = Process.get(@token)
    {:ok, %{"path" => path}} = ScheduledTasks.rotate_webhook_token(%{"id" => @id})
    new = path |> String.split("/") |> List.last()
    Process.put(@token, new)
    Process.put(@tokens, [new | Process.get(@tokens)])
    # Watchers are told before the rotation answers.
    told = told(Process.get(@tokens))

    {ScheduledTasks.webhook(@id, old), ScheduledTasks.deliver(@id, old, signed_request()),
     if(match?({:ok, _}, ScheduledTasks.webhook(@id, new)), do: :ok, else: :error), told}
  end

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

  # Waits, on the service's own notifications, until no run is in flight.
  defp settle do
    {:ok, %{"tasks" => tasks}} = ScheduledTasks.list()

    if Enum.any?(tasks, &(&1["lastRunStatus"] == "running")) do
      receive do
        {:hal_c2_scheduled_tasks, _node, _tasks} -> settle()
      after
        5_000 -> :timeout
      end
    else
      :ok
    end
  end

  defp flush do
    receive do
      {:hal_c2_scheduled_tasks, _, _} -> flush()
    after
      0 -> :ok
    end
  end
end
