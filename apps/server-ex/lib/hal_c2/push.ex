defmodule HalC2.Push do
  @moduledoc """
  Agent push, the deciding half: which phones are registered, and which alerts are
  due when an agent finishes, fails or needs the user (`HalC2.Push.Alerts`).

  A client registers with `register/2` (`hal-c2.registerPush`) under its session,
  naming the UnifiedPush endpoint its distributor gave it; the registration is kept
  in the store's `meta` table, so it survives restarts, and is dropped when the
  client is revoked. Registrations stay the MC's — a phone registers with the MC it
  is paired with — and a notification channel granted `push:deliver` reads them
  (`HalC2.Plugins.Host.push_subscriptions/1`) and drops one whose endpoint is gone.

  The service follows every thread row of the cluster (`HalC2.Shell`) and works out
  the alerts due and the activity card. Carrying an alert anywhere is not the MC's
  job anymore: each evaluation that has alerts due, or a card that changed, is
  handed out as one alert event, `%{"type" => "alert", "due", "activity",
  "sentAt"}`, to the running notification channels (`HalC2.Plugins.alert/1`) and to
  the flows that start on an alert (`HalC2.Flows.alert_event/1`, the `trigger.alert`
  node). The web-push plugin (`plugins/web-push`) is the channel that delivers to
  the registered phones; with no channel on, an alert goes nowhere outside the
  connected clients, whose own notifications are theirs. A failed run, an approval
  and a question go out at once; a finished turn only once its thread has stayed done
  (`HalC2.Push.Alerts.settled/4`), and one that waits is kept in the store, so a
  restart meanwhile does not lose it. The MC records when it
  started, and threads that finished before it say nothing; nor do those of an MC
  whose rows arrive for the first time, as when it joins the cluster (the shell
  sends them even when there are none, so a member's first thread is news). Alerts
  an earlier MC held for a phone's quiet hours (kept beside its registration) are
  handed out once at the first evaluation after it starts, for the channel to hold
  or send by that phone's hours as they stand now.

  `drain/0` evaluates what the shell has sent so far and returns once the alert
  event has been handed out; tests call it instead of waiting. Options: `:clock`
  (a 0-arity function returning ms) and `:emit` (where an alert event goes, in
  place of the channels and flows).
  """

  use GenServer

  alias HalC2.Push.Alerts

  @prefix "push:"
  @held_prefix "push-held:"
  @finished_key "push-finished"

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Registers (or replaces) `session`'s push endpoint: `{:ok, %{}}` or an error map."
  def register(nil, _input), do: {:error, invalid("a paired client session is required")}

  def register(session, input) do
    case validate(input) do
      {:ok, registration} -> GenServer.call(__MODULE__, {:register, session, registration})
      {:error, message} -> {:error, invalid(message)}
    end
  end

  @doc "Drops `session`'s registration, if any."
  def unregister(nil), do: {:ok, %{}}
  def unregister(session), do: GenServer.call(__MODULE__, {:unregister, session})

  @doc "The registrations, by session."
  def registrations, do: GenServer.call(__MODULE__, :registrations)

  @doc "Evaluates what is due now and hands the alert event out."
  def drain, do: GenServer.call(__MODULE__, :drain, :infinity)

  defp invalid(message), do: %{"_tag" => "InvalidPushRegistration", "message" => message}

  # --- validation -------------------------------------------------------------------

  defp validate(
         %{"endpoint" => endpoint, "keys" => %{"p256dh" => p256dh, "auth" => auth}} = input
       )
       when is_binary(endpoint) and is_binary(p256dh) and is_binary(auth) do
    with :ok <- check_endpoint(endpoint),
         {:ok, public} <- decode(p256dh, "keys.p256dh"),
         :ok <- check_point(public),
         {:ok, secret} <- decode(auth, "keys.auth"),
         :ok <- if(byte_size(secret) == 16, do: :ok, else: {:error, "keys.auth must be 16 bytes"}),
         {:ok, muted} <- strings(input["mutedThreads"] || []),
         {:ok, quiet} <- quiet_hours(input["quietHours"]) do
      {:ok,
       %{
         "endpoint" => endpoint,
         "keys" => %{"p256dh" => p256dh, "auth" => auth},
         "distributor" => if(is_binary(input["distributor"]), do: input["distributor"]),
         "liveActivity" => input["liveActivity"] == true,
         "mutedThreads" => muted,
         "quietHours" => quiet
       }}
    end
  end

  defp validate(_input), do: {:error, "an endpoint and keys.p256dh and keys.auth are required"}

  defp check_endpoint(endpoint) do
    case URI.parse(endpoint) do
      %URI{scheme: "https", host: host} when is_binary(host) and host != "" ->
        if public_host?(host), do: :ok, else: {:error, "endpoint must be a public https URL"}

      _ ->
        {:error, "endpoint must be a public https URL"}
    end
  end

  # The literal host; whoever delivers checks what it resolves to as it sends.
  defp public_host?(host) do
    host = host |> String.downcase() |> String.trim_trailing(".")

    case :inet.parse_address(String.to_charlist(host)) do
      {:ok, address} ->
        public_address?(address)

      {:error, _} ->
        Regex.match?(~r/^[a-z0-9.-]+$/, host) and
          host != "metadata.google.internal" and
          host != "localhost" and not String.ends_with?(host, ".localhost")
    end
  end

  # Whether `address` is on the public internet: not this machine, a private or
  # CGNAT (Tailscale) range, link-local, benchmarking, multicast or reserved space,
  # as itself or as an IPv4-mapped IPv6 address. The delivering channel holds its
  # own copy for what a host resolves to; this one only vets a literal host.
  defp public_address?({a, b, _, _}) do
    not (a in [0, 10, 127] or a >= 224 or {a, b} == {169, 254} or
           (a == 172 and b in 16..31) or {a, b} == {192, 168} or
           (a == 100 and b in 64..127) or {a, b} in [{198, 18}, {198, 19}])
  end

  defp public_address?({0, 0, 0, 0, 0, 0xFFFF, g, h}) do
    public_address?({div(g, 256), rem(g, 256), div(h, 256), rem(h, 256)})
  end

  defp public_address?({a, b, c, d, e, f, _, _}) do
    not ({a, b, c, d, e, f} == {0, 0, 0, 0, 0, 0} or a in 0xFC00..0xFDFF or
           a in 0xFE80..0xFEBF or a in 0xFF00..0xFFFF)
  end

  defp decode(value, field) do
    case Base.url_decode64(String.trim_trailing(value, "="), padding: false) do
      {:ok, bytes} -> {:ok, bytes}
      :error -> {:error, "#{field} must be base64url"}
    end
  end

  defp check_point(<<4, _::binary-64>> = public) do
    {_, private} = :crypto.generate_key(:ecdh, :prime256v1)
    _ = :crypto.compute_key(:ecdh, public, private, :prime256v1)
    :ok
  rescue
    _ -> {:error, "keys.p256dh is not a P-256 point"}
  end

  defp check_point(_), do: {:error, "keys.p256dh must be a 65-byte uncompressed P-256 point"}

  defp strings(list) when is_list(list) do
    if Enum.all?(list, &is_binary/1),
      do: {:ok, list},
      else: {:error, "mutedThreads must be a list of strings"}
  end

  defp strings(_), do: {:error, "mutedThreads must be a list of strings"}

  defp quiet_hours(nil), do: {:ok, nil}

  defp quiet_hours(%{"start" => start, "end" => stop} = quiet)
       when start in 0..1439 and stop in 0..1439 do
    offset = quiet["utcOffsetMinutes"] || 0

    if is_integer(offset) and offset in -1440..1440,
      do:
        {:ok,
         %{
           "start" => start,
           "end" => stop,
           "allowApprovals" => quiet["allowApprovals"] == true,
           "utcOffsetMinutes" => offset
         }},
      else: {:error, "quietHours.utcOffsetMinutes must be minutes from UTC"}
  end

  defp quiet_hours(_),
    do: {:error, "quietHours needs start and end in minutes after local midnight"}

  # --- server -----------------------------------------------------------------------

  @impl true
  def init(opts) do
    # No clock is the real one (`now/1`), and no emit the real one (`deliver/2`):
    # a stored anonymous fun would point into the code a hot load purges.
    clock = opts[:clock]
    if Process.whereis(HalC2.Shell), do: :ok = HalC2.Shell.subscribe(self())
    watch_sign_ins()

    registrations = load()
    shell = HalC2.Shell.query(kind: "thread")

    state = %{
      clock: clock,
      emit: opts[:emit],
      started_at: now(clock),
      seen: %{},
      # The MCs whose rows were seen: the first rows of another are a baseline. The
      # shell sends a member's rows whole when it joins, even none, and records a
      # version for every member whose rows it takes (`held_mcs/0`), so one with
      # no threads — or none at all — is covered. A descriptor alone is not: it
      # can arrive before the rows it travels with.
      known:
        MapSet.new([node() | HalC2.Shell.held_mcs()] ++ for({{mc, _id}, _} <- shell, do: mc)),
      registrations: registrations,
      # Alerts an earlier MC held for quiet hours, handed out at the first
      # evaluation; and what of the activity card was last handed out, so an
      # evaluation that changed nothing hands out nothing.
      migrated: take_held(registrations),
      card: :unset,
      card_refresh_at: nil,
      # Finished turns whose threads have yet to stay done (`Alerts.settled/4`).
      finished: load_finished(),
      # Thread rows the shell sent that are not evaluated yet.
      pending: [],
      # Subagents that ask the user while the thread that started them is on no MC whose
      # rows are here, as `%{id => mc}`: told once it is.
      unplaced: %{},
      timer: nil,
      scheduled: false
    }

    # Everything the shell holds now is the baseline, as of startup.
    {seen, _due} = Alerts.observe(%{}, threads(shell), state.started_at)
    if state.migrated != [] or state.finished != %{}, do: send(self(), :tick)
    {:ok, %{state | seen: seen}, :hibernate}
  end

  defp now(nil), do: System.os_time(:millisecond)
  defp now(clock), do: clock.()

  defp deliver(nil, event), do: emit(event)
  defp deliver(fun, event), do: fun.(event)

  # Before finished turns waited, the state had none of them; before subagents were told
  # of, every view was remembered by its thread's own id, and a thread by what it was last
  # told of alone. Its clock and emit were anonymous funs of that code, which a purge
  # kills; one named by its module and function survives a purge and is kept.
  @impl true
  def code_change(_old, state, _extra) do
    state =
      if is_map_key(state, :clock),
        do: Map.put(state, :clock, HalC2.Upgrade.kept_fun(state.clock)),
        else: state

    state =
      if is_map_key(state, :emit),
        do: Map.put(state, :emit, HalC2.Upgrade.kept_fun(state.emit)),
        else: state

    pending =
      for view <- state[:pending] || [] do
        open = if view[:attention], do: [{view.attention, view.attention_at}], else: []
        view |> Map.put_new(:seen_as, view.thread_id) |> Map.put_new(:open, open)
      end

    seen =
      Map.new(state.seen, fn {id, entry} ->
        {last, entry} = Map.pop(entry, :attention)
        {id, Map.put_new(entry, :told, List.wrap(last))}
      end)

    state = state |> Map.put_new(:finished, %{}) |> Map.put_new(:unplaced, %{})
    {:ok, %{state | seen: seen} |> Map.put(:pending, pending)}
  end

  defp load_finished do
    if Process.whereis(HalC2.Store) do
      case HalC2.Store.meta(HalC2.Store.path(), @finished_key) do
        nil -> %{}
        json -> JSON.decode!(json)
      end
    else
      %{}
    end
  end

  # Written before the alerts that leave it go out: a crash between loses one rather than
  # repeats it.
  defp put_finished(%{finished: finished} = state, finished), do: state

  defp put_finished(state, finished) do
    if Process.whereis(HalC2.Store) do
      :ok =
        if finished == %{},
          do: HalC2.Store.delete_meta(@finished_key),
          else: HalC2.Store.put_meta(@finished_key, JSON.encode!(finished))
    end

    %{state | finished: finished}
  end

  # Hears of revoked sessions; later, while the store of sign-ins cannot be read.
  defp watch_sign_ins do
    if Process.whereis(HalC2.Auth), do: {:ok, _, _} = HalC2.Auth.subscribe(self())
    :ok
  rescue
    HalC2.Auth.Unavailable -> Process.send_after(self(), :watch_sign_ins, 1_000)
  end

  # Where an alert event goes: the running notification channels, and the flows
  # that start on an alert.
  defp emit(event) do
    HalC2.Plugins.alert(event)
    HalC2.Flows.alert_event(event)
    :ok
  end

  # Registrations of sessions revoked while the MC was down, and ones saved
  # before the endpoint rules (an http or private host), are deleted, not kept.
  defp load do
    if Process.whereis(HalC2.Store) do
      {valid, dropped} =
        HalC2.Store.metas(HalC2.Store.path(), @prefix)
        |> Enum.map(fn {@prefix <> session, json} -> {session, JSON.decode!(json)} end)
        |> Enum.split_with(fn {session, registration} ->
          valid_session?(session) and is_binary(registration["endpoint"]) and
            check_endpoint(registration["endpoint"]) == :ok
        end)

      for {session, _} <- dropped, do: unpersist(session)
      Map.new(valid)
    else
      %{}
    end
  end

  # Alerts held beside a registration by an MC that still delivered itself: read
  # once, the kept copies deleted, and handed out at the first evaluation for the
  # delivering channel to hold or send. Held alerts of a session no longer
  # registered are dropped with it.
  defp take_held(registrations) do
    if Process.whereis(HalC2.Store) do
      for {@held_prefix <> session, json} <- HalC2.Store.metas(HalC2.Store.path(), @held_prefix),
          reduce: [] do
        held ->
          :ok = HalC2.Store.delete_meta(@held_prefix <> session)

          if Map.has_key?(registrations, session),
            do: held ++ Enum.map(JSON.decode!(json), &held_due/1),
            else: held
      end
    else
      []
    end
  end

  defp held_due(map),
    do: %{
      "id" => map["id"],
      "kind" => map["kind"],
      "key" => map["key"],
      "title" => map["title"],
      "environmentId" => map["environment_id"],
      "threadId" => map["thread_id"]
    }

  defp valid_session?(session) do
    if Process.whereis(HalC2.Auth),
      do: match?({:ok, _}, HalC2.Auth.session_scopes(session)),
      else: true
  rescue
    HalC2.Auth.Unavailable -> true
  end

  @impl true
  def handle_call({:register, session, registration}, _from, state) do
    persist(session, registration)
    state = %{state | registrations: Map.put(state.registrations, session, registration)}
    # Hand the current card out again: this phone has not been sent it.
    {:reply, {:ok, %{}}, evaluate(state, [], true)}
  end

  def handle_call({:unregister, session}, _from, state),
    do: {:reply, {:ok, %{}}, drop(state, session)}

  # A session whose revoke waits to be saved is sent nothing more.
  def handle_call(:registrations, _from, state) do
    refused? = fn {session, _registration} -> HalC2.Auth.refused?(session) end
    {:reply, Map.reject(state.registrations, refused?), state}
  end

  def handle_call(:drain, _from, state) do
    # What the shell sent before this call is in the mailbox once its own reply is.
    if Process.whereis(HalC2.Shell), do: HalC2.Shell.sync()
    {:reply, :ok, state |> take_rows() |> evaluate_rows()}
  end

  # Rows that came in so far, gathered from the mailbox so they are one evaluation.
  defp take_rows(state) do
    receive do
      {:hal_c2_shell, {:rows, mc, rows}} -> state |> put_rows(mc, rows) |> take_rows()
    after
      0 -> state
    end
  end

  # An MC's first rows are what it had when it joined: remembered, not news.
  defp put_rows(state, mc, rows) do
    threads = thread_rows(mc, rows)
    unplaced = unplaced(mc, rows)

    state =
      if MapSet.member?(state.known, mc) do
        waiting = Map.new(unplaced, &{&1["id"], mc})
        ids = for {id, _} <- rows, do: id
        %{state | unplaced: state.unplaced |> Map.drop(ids) |> Map.merge(waiting)}
      else
        asked = Enum.map(unplaced, &Alerts.asking(%{archived: false}, &1))

        %{
          state
          | seen: Alerts.baseline(state.seen, threads ++ asked),
            known: MapSet.put(state.known, mc)
        }
      end

    # A deleted thread has nothing to open: its finished turn is no longer told.
    deleted = for {id, {"thread", %{"deletedAt" => at}}} <- rows, at != nil, do: id
    gone? = &(&1.thread_id in deleted or &1.seen_as in deleted)
    pending = Enum.reject(state.pending, gone?) ++ threads
    put_finished(%{state | pending: pending}, Map.drop(state.finished, deleted))
  end

  # The rows of subagents that ask with no thread here to tell it of.
  defp unplaced(mc, rows) do
    for {_id, {"thread", row}} <- rows,
        Alerts.subagent?(row) and Alerts.asks_user?(row),
        starter(mc, row) == nil,
        do: row
  end

  # The unplaced whose starters came join what is evaluated; those still without wait on.
  defp place(state) do
    rows = for {id, mc} <- state.unplaced, row = HalC2.Shell.row(mc, id), do: {mc, {id, row}}

    unplaced =
      for {mc, row} <- rows, %{"id" => id} <- unplaced(mc, [row]), into: %{}, do: {id, mc}

    placed =
      for {mc, {id, _} = row} <- rows, not is_map_key(unplaced, id), do: thread_rows(mc, [row])

    %{state | unplaced: unplaced, pending: state.pending ++ Enum.concat(placed)}
  end

  defp evaluate_rows(state) do
    state = place(state)
    {seen, due} = Alerts.observe(state.seen, state.pending, state.started_at)
    due = Enum.map(due, &due_json/1)
    {due, finished, seen} = Alerts.settled(state.finished, due, seen, now(state.clock))
    due = Enum.uniq_by(state.migrated ++ due, & &1["id"])

    %{state | seen: seen, pending: [], scheduled: false, migrated: []}
    |> put_finished(finished)
    |> evaluate(due, false)
  end

  @impl true
  def handle_info({:hal_c2_shell, {:rows, mc, rows}}, state) do
    # Rows already in the mailbox join these: one evaluation, so one alert event.
    state = put_rows(state, mc, rows)
    unless state.scheduled, do: send(self(), :evaluate)
    {:noreply, %{state | scheduled: true}}
  end

  def handle_info(:evaluate, state), do: {:noreply, evaluate_rows(state), :hibernate}
  def handle_info(:tick, state), do: {:noreply, evaluate_rows(%{state | timer: nil}), :hibernate}

  # A machine removed from the cluster that joins again is new again.
  def handle_info({:hal_c2_shell, {:mc, mc, :removed}}, state),
    do: {:noreply, %{state | known: MapSet.delete(state.known, mc)}}

  def handle_info(
        {:hal_c2_auth_access, %{"type" => "clientRemoved", "payload" => payload}},
        state
      ),
      do: {:noreply, drop(state, payload["sessionId"])}

  # Sessions revoked before this heard of them are dropped as in `load/0`.
  def handle_info(:watch_sign_ins, state) do
    watch_sign_ins()
    gone = for {session, _} <- state.registrations, not valid_session?(session), do: session
    {:noreply, Enum.reduce(gone, state, &drop(&2, &1))}
  end

  def handle_info(_other, state), do: {:noreply, state}

  defp drop(state, session) do
    if Map.has_key?(state.registrations, session), do: unpersist(session)
    %{state | registrations: Map.delete(state.registrations, session)}
  end

  defp persist(session, registration) do
    if Process.whereis(HalC2.Store),
      do: :ok = HalC2.Store.put_meta(@prefix <> session, JSON.encode!(registration))
  end

  defp unpersist(session) do
    if Process.whereis(HalC2.Store), do: :ok = HalC2.Store.delete_meta(@prefix <> session)
  end

  # --- evaluation -------------------------------------------------------------------

  defp thread_rows(mc, rows),
    do: for({_id, {"thread", row}} <- rows, thread = view(mc, row), do: thread)

  defp threads(rows),
    do: for({{mc, _id}, {"thread", row}} <- rows, thread = view(mc, row), do: thread)

  # A thread's view, or for a subagent that asks the user its starter's. Nil when there is
  # nothing to tell of it.
  defp view(mc, row) do
    cond do
      not Alerts.subagent?(row) ->
        Alerts.thread(environment_id(mc), row, project_title(mc, row["projectId"]))

      Alerts.asks_user?(row) ->
        with {mc, starter} <- starter(mc, row),
             %{} = thread <- view(mc, starter),
             do: Alerts.asking(thread, row)

      true ->
        nil
    end
  end

  # The nearest thread above the subagent of `row` that is not a subagent itself, on
  # whichever MC it is now: `{mc, row}`.
  defp starter(mc, row, depth \\ 0)
  defp starter(_mc, _row, 16), do: nil

  defp starter(mc, row, depth) do
    id = row["lineage"]["parentThreadId"]

    case is_binary(id) && held(mc, id) do
      {mc, parent} ->
        if Alerts.subagent?(parent), do: starter(mc, parent, depth + 1), else: {mc, parent}

      _ ->
        nil
    end
  end

  # Thread `id`'s row and its MC: `mc`'s own, or another's when it moved there.
  defp held(mc, id) do
    here = live({{mc, id}, HalC2.Shell.row(mc, id)})
    here || Enum.find_value(HalC2.Shell.query(id: id, kind: "thread"), &live/1)
  end

  defp live({{mc, _id}, {"thread", row}}), do: if(row["movedTo"] == nil, do: {mc, row})
  defp live(_none), do: nil

  defp environment_id(mc) do
    environments = if Process.whereis(HalC2.Shell), do: HalC2.Shell.environments(), else: []

    case List.keyfind(environments, mc, 0) do
      {_, %{"environmentId" => id}} when is_binary(id) -> id
      _ when mc == node() -> HalC2.Environment.id()
      _ -> to_string(mc)
    end
  end

  defp project_title(_mc, nil), do: nil

  defp project_title(mc, project_id) do
    case HalC2.Shell.row(mc, project_id) do
      {"project", project} -> project["title"]
      _ -> nil
    end
  end

  defp due_json(due),
    do: %{
      "id" => due.id,
      "kind" => due.kind,
      "key" => due.key,
      "title" => due.title,
      "environmentId" => due.environment_id,
      "threadId" => due.thread_id
    }

  # Hands out one alert event when this evaluation has something for a channel:
  # alerts due, a card that changed since the last one handed out, a running card
  # due again before it expires wherever it is shown, or a registration that asks
  # for the card as it stands (`force`).
  defp evaluate(state, due, force) do
    now = now(state.clock)
    all = threads(HalC2.Shell.query(kind: "thread"))
    activity = Alerts.activity(all, now)

    refresh? = state.card_refresh_at != nil and now >= state.card_refresh_at

    state =
      if due != [] or force or refresh? or Alerts.unstamped(activity) != state.card do
        deliver(state.emit, %{
          "type" => "alert",
          "due" => due,
          "activity" => activity,
          "sentAt" => now
        })

        %{
          state
          | card: Alerts.unstamped(activity),
            card_refresh_at: Alerts.refresh_at(activity)
        }
      else
        state
      end

    schedule(state, all, now)
  end

  defp delay(ms), do: ms |> max(0) |> min(:timer.hours(24))

  # Wakes at the next moment something changes with time alone: a finished row leaving
  # the card, a running card due again, a thread that has stayed done.
  defp schedule(state, all, now) do
    if state.timer, do: Process.cancel_timer(state.timer)

    settled = for {_, %{"until" => until}} <- state.finished, do: until
    times = [Alerts.next_expiry(all, now), state.card_refresh_at | settled]

    case Enum.reject(times, &is_nil/1) do
      [] -> %{state | timer: nil}
      # At most a day ahead: it evaluates again then, and a timer cannot wait for ever.
      times -> %{state | timer: Process.send_after(self(), :tick, delay(Enum.min(times) - now))}
    end
  end
end
