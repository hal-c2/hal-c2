defmodule HalC2Plugins.WebPush do
  @moduledoc """
  Web push: the notification channel that carries the MC's alerts to the phones
  registered for push, each through the UnifiedPush endpoint its distributor gave
  it, WebPush-encrypted for that phone (`HalC2Plugins.WebPush.Crypto`), with no
  HAL-C2-hosted service in between.

  The MC decides that a thread needs the user and hands the alert out
  (`%{"type" => "alert", "due", "activity", "sentAt"}`); this plugin reads the
  registrations through the host (`push:deliver`), and per phone: muted threads
  get no alert, alerts due in its quiet hours are held — kept in the plugin's own
  data, so a restart keeps them — and sent at their end, except approvals and
  questions when it lets them through, and several alerts due together go as one
  push, grouped. A phone that asked for live activity is also sent the activity
  card as it changes, and again before the card it holds would expire. Delivery is
  retried with backoff; an endpoint that answers 404 or 410 loses its registration
  (through the host, which keeps them).

  The same delivery is the plugin's `notify` flow node
  (`HalC2Plugins.WebPush.NotifyNode`): the shipped `alerts` flow runs
  `trigger.alert` into it, so an alert can travel through a flow — filtered,
  templated, fanned out — and still land on the phones. An alert that reaches this
  process both ways (as a channel notification and through its own flow) is sent
  to each phone once: what each phone was sent is remembered by alert id.

  The `turn.finished` notifications every channel also hears are not this one's to
  send: a finished turn already arrives as an alert when the MC decides it is due,
  and sending both would tell the phone twice.

  Tests and embedding may stand in for the outside through the `:web_push`
  application setting's `:clock`, `:post`, `:sleep`, `:subscriptions`, `:drop` and
  `:held_path`, as other plugins' settings do; without them the host and the real
  endpoint are used.
  """

  use GenServer

  require Logger

  @behaviour HalC2.Plugins.NotificationChannel

  alias HalC2.Plugins.Host
  alias HalC2Plugins.WebPush.{Crypto, Payload}

  @id "web-push"
  @backoff [1_000, 2_000, 4_000, 8_000, 16_000]
  # Alert ids remembered per phone, so an alert heard twice is sent once. A
  # batch larger than this is remembered whole (see `notify_phone/6`), so the
  # window never drops part of the batch just delivered.
  @remembered 256

  # --- the plugin's callbacks -------------------------------------------------------

  @impl HalC2.Plugins.NotificationChannel
  def start_link(_settings), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @impl HalC2.Plugins.NotificationChannel
  def notify(%{"type" => "alert"} = event, _settings) do
    deliver_event(event)
    :ok
  end

  def notify(_notification, _settings), do: :ok

  @doc "The flow node types this plugin offers (`web-push.notify`), as its manifest declares."
  def node_types, do: [HalC2Plugins.WebPush.NotifyNode]

  # --- delivery, for the notify node and the tests ----------------------------------

  @doc "Hands an alert event to the delivery process, without waiting for the phones."
  def deliver_event(event) do
    if pid = Process.whereis(__MODULE__), do: GenServer.cast(pid, {:event, event})
    :ok
  end

  @doc "Waits until every delivery in flight has been delivered or given up."
  def drain do
    case Process.whereis(__MODULE__) do
      nil -> :ok
      pid -> GenServer.call(pid, :drain, :infinity)
    end
  end

  # --- server -----------------------------------------------------------------------

  @impl true
  def init(_) do
    {:ok,
     %{
       held: load_held(),
       fingerprints: %{},
       sent: %{},
       delivered: %{},
       inflight: %{},
       waiters: [],
       activity: nil,
       timer: nil
     }}
  end

  # Draining evaluates what time alone has made due — held alerts whose quiet
  # hours ended, a card due again — then waits for the deliveries, as the MC's
  # `HalC2.Push.drain/0` evaluates before it answers.
  @impl true
  def handle_call(:drain, from, state),
    do: {:noreply, reply_when_idle(%{fan_out(state, []) | waiters: [from | state.waiters]})}

  @impl true
  def handle_cast({:event, event}, state) do
    {:noreply, state |> Map.put(:activity, event["activity"]) |> fan_out(event["due"] || [])}
  end

  @impl true
  def handle_info(:tick, state), do: {:noreply, fan_out(%{state | timer: nil}, [])}

  def handle_info({:DOWN, ref, :process, _pid, reason}, state) do
    case Map.pop(state.inflight, ref) do
      {nil, _} ->
        {:noreply, state}

      {{session, endpoint}, inflight} ->
        state = %{state | inflight: inflight}

        state =
          case {reason, subscriptions()[session]} do
            {{:shutdown, :gone}, %{"endpoint" => ^endpoint}} -> gone(state, session)
            _ -> state
          end

        {:noreply, reply_when_idle(state)}
    end
  end

  def handle_info(_other, state), do: {:noreply, state}

  defp reply_when_idle(%{inflight: inflight} = state) when map_size(inflight) == 0 do
    for from <- state.waiters, do: GenServer.reply(from, :ok)
    %{state | waiters: []}
  end

  defp reply_when_idle(state), do: state

  # An endpoint that is gone: its registration is the MC's to drop, its held
  # alerts and card are this plugin's to forget.
  defp gone(state, session) do
    drop_subscription(session)

    state = %{
      state
      | sent: Map.delete(state.sent, session),
        delivered: Map.delete(state.delivered, session),
        held: Map.delete(state.held, session)
    }

    persist_held(state.held)
    state
  end

  defp fingerprint(registration),
    do: {registration["endpoint"], registration["keys"] && registration["keys"]["p256dh"]}

  # --- per phone ---------------------------------------------------------------------

  defp fan_out(state, due) do
    now = clock()
    registrations = subscriptions()

    # A phone that registered again — a new endpoint or keys under the same
    # session — is sent the card as it stands, and an alert sent to its old
    # endpoint may be sent to the new one; what it holds for quiet hours stays.
    fingerprints = Map.new(registrations, fn {s, r} -> {s, fingerprint(r)} end)

    replaced =
      for {s, f} <- fingerprints,
          Map.has_key?(state.fingerprints, s),
          state.fingerprints[s] != f,
          do: s

    state = %{
      state
      | fingerprints: fingerprints,
        held: Map.take(state.held, Map.keys(registrations)),
        sent: state.sent |> Map.take(Map.keys(registrations)) |> Map.drop(replaced),
        delivered: state.delivered |> Map.take(Map.keys(registrations)) |> Map.drop(replaced)
    }

    state =
      Enum.reduce(registrations, state, fn {session, registration}, state ->
        notify_phone(state, session, registration, due, state.activity, now)
      end)

    schedule(state, registrations, now)
  end

  defp notify_phone(state, session, registration, due, activity, now) do
    # Mutes name `environment:thread`; the thread keeps its id when it moves.
    muted =
      MapSet.new(registration["mutedThreads"] || [], &(&1 |> String.split(":") |> List.last()))

    sent_ids = Map.get(state.delivered, session, [])
    seen = MapSet.new(sent_ids)
    quiet = registration["quietHours"]

    # A thread muted while its alert was held is muted for that alert too, and an
    # alert this phone was already sent — heard again through the plugin's flow —
    # is not sent twice.
    fresh? = fn alert ->
      not MapSet.member?(muted, alert["threadId"]) and not MapSet.member?(seen, alert["id"])
    end

    mine = Enum.filter(due, fresh?)
    was_held = Map.get(state.held, session, [])
    held = Enum.filter(was_held, fresh?)

    {send_now, held} =
      cond do
        not Payload.quiet?(quiet, now) ->
          {held ++ mine, []}

        quiet["allowApprovals"] ->
          {urgent, rest} = Enum.split_with(mine, &(&1["kind"] in ~w(approval input)))
          {urgent, held ++ rest}

        true ->
          {[], held ++ mine}
      end

    if held != was_held, do: persist_held(Map.put(state.held, session, held))
    state = %{state | held: Map.put(state.held, session, held)}
    alert = if send_now != [], do: Payload.alert(send_now)

    {card, changed?} =
      if registration["liveActivity"],
        do: card(Map.get(state.sent, session), activity, now),
        else: {nil, false}

    if alert != nil or changed? do
      body = Payload.message(alert, card, now)

      # Remember the whole batch just sent, however large, on top of the usual
      # window: the same evaluation heard again (through the plugin's flow)
      # must find every one of its ids here, or the overflow would look fresh
      # and go a second time. A card-only delivery remembers nothing new and
      # must not shrink the window either. The next alert batch trims what
      # came before it back to `@remembered`, so this stays bounded by the
      # window plus one batch.
      ids =
        case Enum.map(send_now, & &1["id"]) do
          [] -> sent_ids
          batch -> Enum.take(sent_ids, -@remembered) ++ batch
        end

      state = %{
        state
        | sent: Map.put(state.sent, session, sent(activity, registration)),
          delivered: Map.put(state.delivered, session, ids)
      }

      deliver(state, session, registration, body, if(alert, do: "high", else: "normal"))
    else
      state
    end
  end

  # What is kept of a card sent: enough to tell whether the next one changed, and
  # when it must go again regardless. A phone without live activity keeps none, so
  # turning it on later sends the card as it stands.
  defp sent(_activity, %{"liveActivity" => false}), do: nil
  defp sent(nil, _registration), do: nil

  defp sent(activity, _registration),
    do: %{card: Payload.unstamped(activity), refresh_at: Payload.refresh_at(activity)}

  # The card to send and whether it must go: changed since the last one sent, or
  # about to expire on the phone while its work goes on; when nothing is left, a
  # cleared card once.
  defp card(last, nil, now), do: {Payload.cleared(now), last != nil}

  defp card(nil, activity, _now), do: {activity, true}

  defp card(last, activity, now),
    do:
      {activity,
       Payload.unstamped(activity) != last.card or
         (last.refresh_at != nil and now >= last.refresh_at)}

  defp deliver(state, session, registration, json, urgency) do
    %{"endpoint" => endpoint, "keys" => %{"p256dh" => p256dh, "auth" => auth}} = registration
    {:ok, public} = decode(p256dh)
    {:ok, secret} = decode(auth)
    body = Crypto.encrypt(json, public, secret)
    post = post()
    sleep = sleep()

    {_pid, ref} =
      spawn_monitor(fn ->
        exit({:shutdown, attempt(post, sleep, endpoint, body, urgency, @backoff)})
      end)

    %{state | inflight: Map.put(state.inflight, ref, {session, endpoint})}
  end

  defp decode(value),
    do: Base.url_decode64(String.trim_trailing(value, "="), padding: false)

  # One request, then one after each backoff step while the endpoint asks for a retry.
  defp attempt(post, sleep, endpoint, body, urgency, backoff) do
    case post.(endpoint, body, urgency) do
      :delivered ->
        :delivered

      :gone ->
        :gone

      {:retry, reason} ->
        case backoff do
          [] ->
            Logger.warning("push to #{URI.parse(endpoint).host} gave up: #{inspect(reason)}")
            :failed

          [wait | rest] ->
            sleep.(wait)
            attempt(post, sleep, endpoint, body, urgency, rest)
        end
    end
  end

  defp delay(ms), do: ms |> max(0) |> min(:timer.hours(24))

  # Wakes at the next moment something changes with time alone: held alerts at the
  # end of quiet hours, a running card due again. (A finished row leaving the card
  # is the core's to notice; it hands a fresh card out then.)
  defp schedule(state, registrations, now) do
    if state.timer, do: Process.cancel_timer(state.timer)

    quiet_ends =
      for {session, [_ | _]} <- state.held,
          registration = registrations[session],
          quiet = registration && registration["quietHours"],
          do: Payload.quiet_end(quiet, now)

    refreshes = for {_session, %{refresh_at: at}} when at != nil <- state.sent, do: at

    case Enum.reject(quiet_ends ++ refreshes, &is_nil/1) do
      [] -> %{state | timer: nil}
      times -> %{state | timer: Process.send_after(self(), :tick, delay(Enum.min(times) - now))}
    end
  end

  # --- held alerts, kept in the plugin's own data ------------------------------------

  defp held_path do
    case option(:held_path) do
      nil -> Path.join(Host.data_dir(@id), "held.json")
      path -> path
    end
  end

  defp load_held do
    case File.read(held_path()) do
      {:ok, json} -> JSON.decode!(json)
      _ -> %{}
    end
  rescue
    _ -> %{}
  end

  defp persist_held(held) do
    path = held_path()
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, JSON.encode!(held))
  rescue
    error -> Logger.warning("web-push could not keep its held alerts: #{inspect(error)}")
  end

  # --- the outside, through the host unless a test stands in -------------------------

  defp option(key), do: Keyword.get(Application.get_env(:hal_c2, :web_push, []), key)

  defp clock, do: (option(:clock) || fn -> System.os_time(:millisecond) end).()
  defp post, do: option(:post) || (&Crypto.post/3)
  defp sleep, do: option(:sleep) || (&Process.sleep/1)

  defp subscriptions do
    case option(:subscriptions) do
      nil ->
        case Host.push_subscriptions(@id) do
          {:ok, registrations} -> registrations
          {:error, message} -> denied(message)
        end

      fun ->
        fun.()
    end
  end

  defp drop_subscription(session) do
    case option(:drop) do
      nil ->
        case Host.drop_push_subscription(@id, session) do
          :ok -> :ok
          {:error, message} -> denied(message)
        end

      fun ->
        fun.(session)
    end
  end

  defp denied(message) do
    Logger.warning("web-push: #{message}")
    %{}
  end
end

defmodule HalC2Plugins.WebPush.NotifyNode do
  @moduledoc """
  The `web-push.notify` node: carries the alert on its input to the phones
  registered for push, as the plugin's channel does (`HalC2Plugins.WebPush`). The
  shipped `alerts` flow runs the core `trigger.alert` into it, so editing that
  flow — a filter, a template, a second channel beside it — changes what reaches
  the phones without changing the plugin. An alert the channel already sent is
  not sent again from here.
  """

  @behaviour HalC2.Flows.NodeType

  def spec do
    %{
      "type" => "notify",
      "label" => "Push to phones",
      "description" =>
        "Sends the alert to every phone registered for push, through its UnifiedPush distributor.",
      "category" => "effect",
      "role" => "sink",
      "pluginId" => nil,
      "inputs" => [%{"id" => "event", "label" => "Alert", "type" => "event", "optional" => false}],
      "outputs" => [],
      "config" => [],
      "permissions" => ["push:deliver"]
    }
  end

  def run(%{"event" => %{} = event}, _config, _ctx) do
    HalC2Plugins.WebPush.deliver_event(event)
    HalC2Plugins.WebPush.drain()
    {:ok, %{}}
  end

  def run(_inputs, _config, _ctx), do: {:error, "The notify node was given no alert."}
end
