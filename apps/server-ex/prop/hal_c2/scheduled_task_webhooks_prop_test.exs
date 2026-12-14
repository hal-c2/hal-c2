defmodule HalC2.ScheduledTaskWebhooksPropTest do
  @moduledoc """
  A webhook task (`HalC2.ScheduledTasks.webhook/2` and `deliver/2`) against a model of
  what it lets through. One task, saved and resaved with or without a signature, a
  filter, a duplicate key and turned on or off, takes requests that match, that its
  filter turns away, and that carry a forged signature, while the clock moves, the
  service restarts, its URL is given a new token and the task is deleted and made
  again, and edited by a client that sends back the schedule it read, sends none, or
  sends a timed one in its place.

  The promises modelled: a request is checked in order — a wrong token or no task is
  not found, a bad signature is refused (401), a filtered one and one for a paused task
  are ignored, more than 60 that passed the checks in a minute are refused (429), and
  one whose duplicate key was seen in the last 7 days is ignored as a duplicate (and
  counts toward the 60); anything else runs the task once. The log keeps the last 50
  accepted and the last 20 ignored, at most 10 ignored written a minute. A restart
  forgets the minute's counts and keeps the log and the keys. A new token turns the
  old one away at once. A client's edit that sends the schedule as read, or none, keeps
  the trigger, its signature, filter, duplicate key and URL; one that sends a timed
  schedule without saying it replaces the webhook is refused and changes nothing. A
  task deleted and made again under the same id has a new URL
  and starts with nothing counted, logged or seen.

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

    Application.put_env(:hal_c2, :scheduled_tasks_clock, fn ->
      DateTime.from_unix!(:persistent_term.get(@clock), :millisecond)
    end)

    test = self()

    Application.put_env(:hal_c2, :scheduled_tasks_fire, fn _record, _key ->
      send(test, :fired)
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
    Application.delete_env(:hal_c2, :scheduled_tasks_clock)
    Application.delete_env(:hal_c2, :scheduled_tasks_fire)
  end

  # --- model ------------------------------------------------------------------

  # task: nil, or what it was saved with (signed, filtered, replay, enabled).
  # hits: when requests passed the checks this minute (kept in memory).
  # logged: when ignored requests were written this minute (kept in memory).
  # keys: duplicate key => when it was seen. accepted: entries in the log (≤ 50).
  # ignored: the ignored log's outcomes, newest first (≤ 20).
  def initial_state do
    %{
      now: DateTime.to_unix(@start, :millisecond),
      task: nil,
      hits: [],
      logged: [],
      keys: %{},
      accepted: 0,
      ignored: []
    }
  end

  def command(state) do
    save =
      {:call, __MODULE__, :save, [bool(), bool(), bool(), frequency([{4, true}, {1, false}])]}

    if state.task == nil do
      frequency([{5, save}, {1, {:call, __MODULE__, :advance, [advance()]}}])
    else
      frequency([
        {2, save},
        {2, {:call, __MODULE__, :edit, [oneof([:as_read, :omitted, :timed])]}},
        {10, {:call, __MODULE__, :deliver, [oneof([:match, :miss, :forged]), key()]}},
        {1, {:call, __MODULE__, :burst, []}},
        {3, {:call, __MODULE__, :advance, [advance()]}},
        {2, {:call, __MODULE__, :restart, []}},
        {1, {:call, __MODULE__, :rotate, []}},
        {1, {:call, __MODULE__, :delete, []}}
      ])
    end
  end

  defp key, do: oneof(["k1", "k2", "k3"])
  defp advance, do: oneof([1_000, 30_000, 61_000, 8 * 86_400_000])

  def precondition(_state, {:call, _, :save, _}), do: true
  def precondition(_state, {:call, _, :advance, _}), do: true
  def precondition(%{task: task}, _call), do: task != nil

  def next_state(state, _result, {:call, _, :save, [signed, filtered, replay, enabled]}),
    do: %{state | task: %{signed: signed, filtered: filtered, replay: replay, enabled: enabled}}

  def next_state(state, _result, {:call, _, :deliver, [kind, key]}),
    do: elem(delivered(state, kind, key), 0)

  def next_state(state, _result, {:call, _, :burst, []}), do: burst_model(state)
  def next_state(state, _result, {:call, _, :advance, [ms]}), do: %{state | now: state.now + ms}
  def next_state(state, _result, {:call, _, :restart, []}), do: %{state | hits: [], logged: []}
  def next_state(state, _result, {:call, _, :rotate, []}), do: state
  def next_state(state, _result, {:call, _, :edit, _}), do: state

  def next_state(state, _result, {:call, _, :delete, []}),
    do: %{initial_state() | now: state.now}

  def postcondition(state, {:call, _, :deliver, [kind, key]}, {outcome, fired, log}) do
    {next, expected} = delivered(state, kind, key)

    outcome == expected and fired == if(expected == :accepted, do: 1, else: 0) and
      log == log_of(next)
  end

  def postcondition(state, {:call, _, :burst, []}, {outcomes, fired, log}) do
    {next, expected} = burst_outcomes(state)

    outcomes == expected and fired == Enum.count(expected, &(&1 == :accepted)) and
      log == log_of(next)
  end

  def postcondition(state, {:call, _, :restart, []}, log), do: log == log_of(state)

  # The old token is turned away and the new one is not.
  def postcondition(_state, {:call, _, :rotate, []}, {old, new}),
    do: old == :not_found and new == :ok

  # The deleted task's URL is gone. One made again under its id starts empty: the model
  # forgets everything, so anything the service kept shows in the next request's answer.
  def postcondition(_state, {:call, _, :delete, []}, old), do: old == :not_found

  def postcondition(_state, {:call, _, :save, _}, result), do: result == :ok

  # Saved unless it sent a timed schedule, and the URL still runs the task either way;
  # the deliveries after it check the rest is kept.
  def postcondition(_state, {:call, _, :edit, [kind]}, result),
    do: result == {kind != :timed, true}

  def postcondition(_state, _call, _result), do: true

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

      length(hits) >= 60 ->
        {ignore(state, "rateLimited"), :rate_limited}

      task.replay and Map.has_key?(keys, key) ->
        {ignore(%{state | hits: [now | hits]}, "duplicate"), :duplicate}

      true ->
        keys = if task.replay, do: Map.put(keys, key, now), else: keys

        {%{state | hits: [now | hits], keys: keys, accepted: min(state.accepted + 1, 50)},
         :accepted}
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

  defp recent(times, now), do: Enum.filter(times, &(now - &1 < @minute))

  defp log_of(state), do: {state.accepted, state.ignored}

  # --- the service -------------------------------------------------------------

  def save(signed, filtered, replay, enabled) do
    flush()

    schedule = %{
      "type" => "webhook",
      "signature" =>
        if(signed,
          do: %{
            "header" => "X-Hub-Signature-256",
            "encoding" => "hex",
            "prefix" => "sha256=",
            "secret" => @secret
          }
        ),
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
      Process.put(@token, path |> String.split("/") |> List.last())
      :ok
    end
  end

  # A client's edit of the task as it lists it: a new title, and the schedule as read,
  # none, or the daily one a client without webhook forms would show.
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
      end

    saved = match?({:ok, _}, ScheduledTasks.upsert(input))
    {saved, match?({:ok, _}, ScheduledTasks.webhook(@id, Process.get(@token)))}
  end

  def deliver(kind, key) do
    flush()
    outcome = request(kind, key)
    {outcome, fired(), log()}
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

  def rotate do
    old = Process.get(@token)
    {:ok, %{"path" => path}} = ScheduledTasks.rotate_webhook_token(%{"id" => @id})
    new = path |> String.split("/") |> List.last()
    Process.put(@token, new)

    {ScheduledTasks.webhook(@id, old),
     if(match?({:ok, _}, ScheduledTasks.webhook(@id, new)), do: :ok, else: :error)}
  end

  def delete do
    old = Process.get(@token)
    {:ok, _} = ScheduledTasks.delete(%{"id" => @id})
    ScheduledTasks.webhook(@id, old)
  end

  # One request to the task's URL, as the endpoint makes it, and its outcome once a
  # run it started is recorded.
  defp request(kind, key) do
    body = JSON.encode!(%{"action" => if(kind == :miss, do: "closed", else: "opened")})
    mac = :crypto.mac(:hmac, :sha256, if(kind == :forged, do: "wrong", else: @secret), body)

    headers = [
      {"x-request-id", key},
      {"x-hub-signature-256", "sha256=" <> Base.encode16(mac, case: :lower)}
    ]

    case ScheduledTasks.webhook(@id, Process.get(@token)) do
      {:ok, hook} ->
        case ScheduledTasks.deliver(hook, Webhook.request(headers, "", body)) do
          {:accepted, _} ->
            settle()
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

      other ->
        other
    end
  end

  # The task's log: how many accepted, all succeeded, and the ignored outcomes newest
  # first.
  defp log do
    {:ok, %{"deliveries" => deliveries}} = ScheduledTasks.webhook_deliveries(%{"id" => @id})
    {accepted, ignored} = Enum.split_with(deliveries, &(&1["outcome"] == "accepted"))
    true = Enum.all?(accepted, &(&1["status"] == "succeeded"))
    {length(accepted), Enum.map(ignored, & &1["outcome"])}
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
