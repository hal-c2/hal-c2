defmodule HalC2.ProviderUsageLimits do
  @moduledoc """
  Subscription quota on this MC's provider entries (`ServerProvider.usageLimits`).

  A probe reads the whole picture: Codex's `account/rateLimits/read` from a
  short-lived `codex app-server`, Claude's `get_usage` from a short-lived `claude`
  session (`HalC2.ProviderUsageLimits.Codex`, `HalC2.ProviderUsageLimits.Claude`), and the
  Grok, Cursor and OpenCode Go accounts from their vendors
  (`HalC2.ProviderUsageLimits.Acp`). Probes run at boot, on `server.refreshProviders`
  (`refresh/1`), when an instance's settings change, and every
  `providerHealthRefreshInterval` while a client in front shows provider status. A
  disabled or missing provider is not probed and shows no limits. Turns
  fill in between: the thread runtimes pass on the rate-limit updates their
  providers stream (`update/2`, `claude_event/2`), which merge by window id into the
  turn's own instance entry, so one account never overwrites another's quota.
  Which instance an update belongs to is the runtimes' call — each resolves
  its turn's instance against settings here, once, at capture — and this
  service publishes what it is given; a probe sweep drops published entries
  for instances settings no longer have.

  A probe that fails keeps the last good windows; `unsupported` (an API key account)
  replaces them. `HalC2.Environment.providers/0` reads the published limits from ETS, so
  it never waits on a probe, and every change makes clients read the provider list
  again (`HalC2.Settings.notify_providers/0`).

  `provider.consumeResetCredit` redeems a reset credit of a Codex instance here, or
  a hub account's through `HalC2.UsageLimitSources`. Clients that answer `/usage-limits`
  themselves see it offered by every provider with limits to show (`with_command/2`).
  """

  use GenServer

  require Logger

  alias HalC2.ProviderUsageLimits.{Acp, Claude, Codex}

  @instances ["codex", "claudeAgent"]
  @kind_order %{"session" => 0, "weekly" => 1, "monthly" => 2, "other" => 3}
  @probe_timeout 30_000
  # How often the Codex logins (`auth.json`) are looked at for a sign-in or sign-out
  # made outside HAL-C2; a login's several writes land in one look.
  @login_poll 2_000

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc "The published limits of one instance, or nil."
  def get(instance) do
    case :ets.lookup(__MODULE__, instance) do
      [{_, limits}] -> limits
      [] -> nil
    end
  rescue
    ArgumentError -> nil
  end

  @doc """
  A provider entry with its published `usageLimits`, the slash commands its CLI
  reported, and the signed-in account's
  email, type and label on its `auth` (clients merge one account seen on several
  environments by its email).
  """
  def put(%{"instanceId" => instance} = entry) do
    entry =
      case get(instance) do
        nil -> entry
        limits -> Map.put(entry, "usageLimits", limits)
      end

    entry = put_commands(entry, lookup({:commands, instance}))

    case {lookup({:account, instance}), entry} do
      {%{} = account, %{"auth" => %{} = auth}} when map_size(account) > 0 ->
        # A signed-out account carries the hint that puts the entry in error.
        {hint, account} = Map.pop(account, "message")
        entry = Map.put(entry, "auth", Map.merge(auth, account))
        if hint, do: Map.merge(entry, %{"status" => "error", "message" => hint}), else: entry

      _ ->
        entry
    end
  end

  # The CLI's own slash commands join the ones the entry always offers.
  defp put_commands(entry, [_ | _] = commands) do
    listed = Map.get(entry, "slashCommands", [])
    names = MapSet.new(listed, & &1["name"])
    Map.put(entry, "slashCommands", listed ++ Enum.reject(commands, &(&1["name"] in names)))
  end

  defp put_commands(entry, _), do: entry

  @doc "Records the slash commands (and skills) a probe saw `instance`'s CLI report."
  def remember_commands(instance, commands),
    do: GenServer.cast(__MODULE__, {:commands, instance, commands})

  @doc """
  Records the account a probe saw for `instance` (`auth` fields); a signed-out one
  also has the `message` telling the user how to sign in.
  """
  def remember_account(instance, account),
    do: GenServer.cast(__MODULE__, {:account, instance, account})

  @doc """
  The sign-in status a probe last recorded for `instance`
  (`"unauthenticated"` for a signed-out account), or nil when none has.
  """
  def account_status(instance) do
    case lookup({:account, instance}) do
      %{"status" => status} -> status
      _ -> nil
    end
  end

  defp lookup(key) do
    case :ets.lookup(__MODULE__, key) do
      [{_, value}] -> value
      [] -> nil
    end
  rescue
    ArgumentError -> nil
  end

  @doc "Probes the given instances now and publishes what they report."
  def refresh(instances \\ nil) do
    instances = if instances, do: Enum.filter(instances, &(&1 in all())), else: all()
    GenServer.call(__MODULE__, {:refresh, instances}, 60_000)
  catch
    :exit, {:noproc, _} -> :ok
  end

  @doc "Merges a turn's sparse window update (`[ServerProviderUsageWindow]`) into `instance`."
  def update(_instance, []), do: :ok
  def update(instance, windows), do: GenServer.cast(__MODULE__, {:update, instance, windows})

  @doc "Merges a Claude `rate_limit_event`'s `rate_limit_info` into `instance`."
  def claude_event(instance, info),
    do: GenServer.cast(__MODULE__, {:claude_event, instance, info})

  @doc "`provider.consumeResetCredit`."
  def consume_reset_credit(%{"sourceId" => _} = input),
    do: HalC2.UsageLimitSources.consume_reset_credit(input)

  # A Codex instance that is off or missing is not probed, so it has no credits to
  # show and a redemption could never be confirmed.
  def consume_reset_credit(%{"instanceId" => instance}) do
    codex? = driver(instance) == "codex"

    cond do
      codex? and probed?(instance) ->
        GenServer.call(__MODULE__, {:consume_codex, instance}, 90_000)

      not codex? and Enum.any?(HalC2.Environment.providers(), &(&1["instanceId"] == instance)) ->
        setup_error(instance, "This provider does not bank reset credits.")

      true ->
        setup_error(instance, "Provider instance not found.")
    end
  end

  @doc """
  How often provider status (and quota) is re-read: the settings'
  `providerHealthRefreshInterval` in ms, or `:off` when it is zero.
  """
  def interval do
    case HalC2.BackgroundPolicy.settings()["providerHealthRefreshInterval"] do
      ms when is_number(ms) and ms > 0 -> round(ms)
      _ -> :off
    end
  end

  @doc "Whether a client in front shows provider status (`HalC2.BackgroundPolicy`)."
  def wanted?(instances \\ []) do
    Enum.any?(
      [
        %{"type" => "provider-status"}
        | for(i <- instances, do: %{"type" => "provider-status", "instanceId" => i})
      ],
      &HalC2.BackgroundPolicy.run_scope_work?/1
    )
  end

  @doc """
  `GET url` with a bearer token (or `{:basic, user, password}`, or nil for none):
  `{:ok, status, decoded_json_or_nil}` or `{:error, reason}`.
  """
  def get_json(url, auth, timeout) do
    headers =
      case auth do
        nil ->
          []

        {:basic, user, password} ->
          [{~c"authorization", ~c"Basic " ++ to_charlist(Base.encode64("#{user}:#{password}"))}]

        token ->
          [{~c"authorization", to_charlist("Bearer " <> token)}]
      end

    request = {to_charlist(url), headers}

    ssl = [
      verify: :verify_peer,
      cacerts: :public_key.cacerts_get(),
      depth: 4,
      customize_hostname_check: [match_fun: :public_key.pkix_verify_hostname_match_fun(:https)]
    ]

    case :httpc.request(:get, request, [timeout: timeout, connect_timeout: timeout, ssl: ssl],
           body_format: :binary
         ) do
      {:ok, {{_, status, _}, _, body}} ->
        decoded =
          case JSON.decode(body) do
            {:ok, json} -> json
            _ -> nil
          end

        {:ok, status, decoded}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # --- the /usage-limits command -------------------------------------------------

  @usage_limits_command %{
    "name" => "usage-limits",
    "description" => "Show this provider's usage limits"
  }

  @doc """
  The provider entries as a client that answers `/usage-limits` itself sees them (a
  config subscription with `usageLimitsCommand`): every driver with limits to show,
  its own or a hub account's (`sources`), offers the command, in its workspace
  catalogs too. Other clients would send it to the agent as a prompt, so they never
  get it.
  """
  def with_command(providers, sources) do
    covered = command_coverage(sources)
    native = for entry <- providers, shows_limits?(entry), into: MapSet.new(), do: entry["driver"]

    Enum.map(providers, fn entry ->
      if :any in covered or entry["driver"] in covered or entry["driver"] in native,
        do: offer_command(entry),
        else: entry
    end)
  end

  @doc """
  The drivers the usage-limit sources offer the command to. A source that failed to
  read has no accounts and counts for every driver (`:any`), so its error stays one
  command away. Two snapshots with the same coverage need no new provider list.
  """
  def command_coverage(sources) do
    Enum.reduce(List.wrap(sources), MapSet.new(), fn source, covered ->
      case {source["accounts"] || [], source["error"]} do
        {[], error} when error != nil -> MapSet.put(covered, :any)
        {accounts, _} -> Enum.into(accounts, covered, & &1["driver"])
      end
    end)
  end

  # An entry the Limits view would show: on, installed, usable, and reporting limits.
  defp shows_limits?(entry),
    do:
      entry["enabled"] == true and entry["installed"] == true and
        entry["availability"] != "unavailable" and entry["usageLimits"] != nil

  defp offer_command(entry) do
    add = fn commands ->
      Enum.reject(commands || [], &(&1["name"] == @usage_limits_command["name"])) ++
        [@usage_limits_command]
    end

    entry = Map.update(entry, "slashCommands", add.([]), add)

    case entry["workspaceSnapshots"] do
      [_ | _] = snapshots ->
        Map.put(
          entry,
          "workspaceSnapshots",
          Enum.map(snapshots, &Map.update(&1, "slashCommands", add.([]), add))
        )

      _ ->
        entry
    end
  end

  # --- shaping -------------------------------------------------------------------

  @doc "`ServerProviderUsageLimits` with its windows in display order."
  def limits(checked_at, windows),
    do: %{"checkedAt" => checked_at, "windows" => Enum.sort_by(windows, &sort_key/1)}

  @doc "Limits that could not be read (`probeFailed`) or never can be (`unsupported`)."
  def unavailable(checked_at, reason, message \\ nil) do
    %{
      "checkedAt" => checked_at,
      "windows" => [],
      "unavailable" =>
        if(message, do: %{"reason" => reason, "message" => message}, else: %{"reason" => reason})
    }
  end

  @doc """
  Folds a sparse update into the published limits: windows upsert by id, and one that
  arrives without `resetsAt` or `windowDurationMins` keeps what was known. Returns
  `previous` itself when nothing changed, and leaves `unsupported` alone.
  """
  def merge(previous, [], _checked_at), do: previous
  def merge(%{"unavailable" => %{"reason" => "unsupported"}} = previous, _, _), do: previous

  def merge(previous, windows, checked_at) do
    known = Map.new((previous || %{})["windows"] || [], &{&1["id"], &1})

    {merged, changed} =
      Enum.reduce(windows, {known, false}, fn window, {acc, changed} ->
        existing = acc[window["id"]]

        next =
          window
          |> Map.update!("usedPercent", &clamp/1)
          |> keep(existing, "resetsAt")
          |> keep(existing, "windowDurationMins")

        if existing == next, do: {acc, changed}, else: {Map.put(acc, next["id"], next), true}
      end)

    # A kept failed-check marker does not make an unchanged reading a change: that
    # would republish (and push to every client) on each event of a turn.
    if not changed and previous != nil and failed_marker(previous) == previous["unavailable"] do
      previous
    else
      checked_at
      |> limits(Map.values(merged))
      |> put_present("resetCredits", (previous || %{})["resetCredits"])
      |> put_present("unavailable", failed_marker(previous))
    end
  end

  # A reading from a running turn is not a check: a failed check stays marked until a
  # full check succeeds.
  defp failed_marker(%{"unavailable" => %{"reason" => "probeFailed"} = marker}), do: marker
  defp failed_marker(_), do: nil

  @doc "What to publish after a probe: a failed probe keeps the last good windows."
  def after_probe(%{} = published, %{"unavailable" => %{"reason" => "probeFailed"}})
      when not is_map_key(published, "unavailable"),
      do: published

  # Readings a turn reported under a failed-check marker survive the next failed check,
  # which names its own reason.
  def after_probe(
        %{"windows" => [_ | _], "unavailable" => %{"reason" => "probeFailed"}} = published,
        %{"unavailable" => %{"reason" => "probeFailed"} = marker}
      ),
      do: Map.put(published, "unavailable", marker)

  def after_probe(_published, probed), do: probed

  def clamp(value) when is_number(value), do: value |> max(0) |> min(100)
  def clamp(_), do: 0

  @doc "Epoch seconds as the ISO timestamp clients expect, or nil."
  def iso_from_seconds(value) when is_number(value) and value > 0,
    do: round(value * 1000) |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()

  def iso_from_seconds(_), do: nil

  @doc "An ISO timestamp normalised to UTC milliseconds, or nil."
  def iso(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, dt, _} ->
        {us, _} = dt.microsecond
        DateTime.to_iso8601(%{dt | microsecond: {div(us, 1000) * 1000, 3}})

      _ ->
        nil
    end
  end

  def iso(_), do: nil

  @doc "Adds `key => value` unless the value is nil."
  def put_present(map, _key, nil), do: map
  def put_present(map, key, value), do: Map.put(map, key, value)

  defp keep(window, existing, key) do
    if window[key] == nil and existing[key] != nil,
      do: Map.put(window, key, existing[key]),
      else: window
  end

  defp sort_key(window), do: {Map.get(@kind_order, window["kind"], 3), window["id"]}

  # Plugins hear when another account signs in to `instance`
  # (`HalC2.Plugins.provider_account/1`): not on its first sighting since this process
  # started, not on a sign-out, and not when only the plan or label of the same account
  # changed. A sign-out keeps the last account, so signing back in to it is no change.
  defp signed_in(instance, account) do
    with who when who != nil <- identity(account) do
      before = lookup({:signed_in, instance})
      :ets.insert(__MODULE__, {{:signed_in, instance}, who})
      if before not in [nil, who], do: HalC2.Plugins.provider_account(instance)
    end
  end

  # The account's email, or for one without (an API key, a cloud provider) its kind.
  defp identity(%{"status" => "unauthenticated"}), do: nil
  defp identity(%{"email" => email}) when is_binary(email) and email != "", do: email
  defp identity(%{"type" => type}) when is_binary(type), do: {:type, type}
  defp identity(_account), do: nil

  # --- server --------------------------------------------------------------------

  @impl true
  def init(nil) do
    Process.flag(:trap_exit, true)
    :ets.new(__MODULE__, [:named_table, :protected, read_concurrency: true])
    HalC2.Settings.watch(self())

    {:ok,
     %{
       claude_names: %{},
       redeem_keys: %{},
       providers: provider_settings(HalC2.Settings.settings())
     }, {:continue, :boot}}
  end

  # A process from before settings were watched starts watching them. Settings may be
  # suspended for the same upgrade, so the call waits for the next message.
  @impl true
  def code_change(_old_vsn, state, _extra) do
    unless Map.has_key?(state, :providers), do: send(self(), :watch_settings)
    unless Map.has_key?(state, :logins), do: send(self(), :watch_logins)

    {:ok,
     state
     |> Map.put_new(:providers, nil)
     |> Map.put_new(:logins, %{})
     |> Map.update(:claude_names, %{}, fn
       names when is_map(names) -> names
       nil -> %{}
       name -> %{"claudeAgent" => name}
     end)
     |> upgrade_redeem_key()}
  end

  # The one pending attempt from when only the built-in instance could redeem.
  defp upgrade_redeem_key(state) do
    {key, state} = Map.pop(state, :redeem_key)
    Map.put_new(state, :redeem_keys, if(key, do: %{"codex" => key}, else: %{}))
  end

  @impl true
  def handle_continue(:boot, state) do
    state = probe(state, all())
    schedule()
    {:noreply, state |> Map.put(:logins, logins()) |> watch_logins_later()}
  end

  @impl true
  def handle_call({:refresh, instances}, _from, state),
    do: {:reply, :ok, probe(state, instances)}

  # A call queued across a hot upgrade, from when only the built-in instance redeemed.
  def handle_call(:consume_codex, from, state),
    do: handle_call({:consume_codex, "codex"}, from, state)

  # One redemption at a time, with one idempotency key per instance kept until Codex
  # reports an outcome, so a retry after a timeout is the same attempt rather than a
  # second credit.
  def handle_call({:consume_codex, instance}, _from, state) do
    key = state.redeem_keys[instance] || HalC2.Environment.uuid4()

    case run(fn -> Codex.consume(key, instance) end, 25_000) do
      {:ok, outcome} ->
        before = get(instance)
        state = probe(%{state | redeem_keys: Map.delete(state.redeem_keys, instance)}, [instance])
        now = get(instance)

        if now == nil or now["checkedAt"] == (before || %{})["checkedAt"] or
             get_in(now, ["unavailable", "reason"]) == "probeFailed" do
          {:reply, setup_error(instance, unconfirmed(outcome)), state}
        else
          {:reply, {:ok, %{"outcome" => outcome}}, state}
        end

      failure ->
        Logger.warning("Codex reset credit redemption failed: #{inspect(failure)}")

        {:reply, setup_error(instance, "Codex could not redeem the reset credit."),
         %{state | redeem_keys: Map.put(state.redeem_keys, instance, key)}}
    end
  end

  # Only a redemption that reset the limit needs its new limits confirmed; a refused one
  # says why, since nothing was applied.
  defp unconfirmed("alreadyRedeemed"), do: "That credit was already redeemed."
  defp unconfirmed("nothingToReset"), do: "Nothing to reset right now."
  defp unconfirmed("noCredit"), do: "No reset credit left."

  defp unconfirmed(_),
    do: "The reset was applied, but Codex could not confirm the new limits. Refresh to check."

  @impl true
  def handle_cast({key, instance, value}, state) when key in [:account, :commands] do
    if lookup({key, instance}) != value do
      :ets.insert(__MODULE__, {{key, instance}, value})
      if key == :account, do: signed_in(instance, value)
      HalC2.Settings.notify_providers()
    end

    {:noreply, state}
  end

  def handle_cast({:update, instance, windows}, state) do
    publish(instance, merge(get(instance), windows, HalC2.Orchestration.Entities.now()))
    {:noreply, state}
  end

  # A cast queued across a hot upgrade, from when every event was the built-in's.
  def handle_cast({:claude_event, info}, state),
    do: handle_cast({:claude_event, "claudeAgent", info}, state)

  def handle_cast({:claude_event, instance, info}, state) do
    case Claude.event_window(info, claude_names(state)[instance]) do
      nil -> :ok
      window -> handle_cast({:update, instance, [window]}, state)
    end

    {:noreply, state}
  end

  # The model-scoped weekly name each probed Claude instance saw, for its turn's
  # updates to reuse (`claude_names` predates per-instance probes as one name).
  defp claude_names(state),
    do: if(is_map(state[:claude_names]), do: state[:claude_names], else: %{})

  @impl true
  def handle_info(:tick, state) do
    state =
      if wanted?(all()) and interval() != :off, do: probe(state, all()), else: state

    schedule()
    {:noreply, state}
  end

  # An instance whose settings changed (enabled, binary, home, endpoint) is read again
  # at once; one that was turned off loses its limits in `probe/2`.
  def handle_info({:hal_c2_settings, _mc, settings}, state) do
    now = provider_settings(settings)
    changed = changed_ids(state.providers, now)
    affected = for id <- all(), id in changed or HalC2.Acp.driver(id) in changed, do: id
    state = %{state | providers: now}
    {:noreply, if(changed == [], do: state, else: probe(state, affected))}
  end

  # A Codex CLI login that appeared, changed or went (`codex login`, `codex logout`)
  # since the last look is read again at once, rather than at the next interval.
  def handle_info(:watch_logins, state) do
    before = Map.get(state, :logins, %{})
    now = logins()
    changed = for {instance, seen} <- now, Map.get(before, instance, seen) != seen, do: instance
    state = state |> Map.put(:logins, now) |> watch_logins_later()
    {:noreply, if(changed == [], do: state, else: probe(state, changed))}
  end

  def handle_info(:watch_settings, state) do
    HalC2.Settings.watch(self())
    {:noreply, %{state | providers: provider_settings(HalC2.Settings.settings())}}
  end

  def handle_info(_other, state), do: {:noreply, state}

  defp login_poll, do: Application.get_env(:hal_c2, :codex_login_poll, @login_poll)

  # One pending look at a time, however often one is asked for early.
  defp watch_logins_later(state) do
    if timer = state[:login_timer], do: Process.cancel_timer(timer)
    Map.put(state, :login_timer, Process.send_after(self(), :watch_logins, login_poll()))
  end

  defp provider_settings(settings),
    do: Map.take(settings, ["providers", "providerInstances"])

  # The instance ids (or drivers) whose `providers` or `providerInstances` entry changed.
  defp changed_ids(before, now) do
    for section <- ["providers", "providerInstances"],
        old = before[section] || %{},
        new = now[section] || %{},
        id <- Enum.uniq(Map.keys(old) ++ Map.keys(new)),
        old[id] != new[id],
        uniq: true,
        do: id
  end

  # The instances with published limits.
  defp published,
    do: :ets.select(__MODULE__, [{{:"$1", :_}, [{:is_binary, :"$1"}], [:"$1"]}])

  defp schedule do
    ms = with :off <- interval(), do: 60_000
    Process.send_after(self(), :tick, ms)
  end

  defp probe(state, instances) do
    checked_at = HalC2.Orchestration.Entities.now()
    all = all()

    # Limits of a provider that was disabled or went missing are not shown.
    for instance <- published(), instance not in all or not probed?(instance) do
      :ets.delete(__MODULE__, instance)
      HalC2.Settings.notify_providers()
    end

    # Its probed bucket name and pending redemption go too, so a later instance
    # reusing the id never acts under the previous account's.
    state = %{
      state
      | claude_names: Map.take(claude_names(state), all),
        redeem_keys: Map.take(state.redeem_keys, all)
    }

    probes =
      for instance <- instances, probed?(instance) do
        {instance, Task.async(fn -> probe_instance(instance, checked_at) end)}
      end

    results = Task.yield_many(Enum.map(probes, &elem(&1, 1)), @probe_timeout)

    Enum.zip(probes, results)
    |> Enum.reduce(state, fn {{instance, task}, {_, result}}, state ->
      if result == nil, do: Task.shutdown(task, :brutal_kill)

      {probed, state} =
        case result do
          # A failed read keeps the bucket name the last good one saw.
          {:ok, {%{"unavailable" => %{"reason" => "probeFailed"}} = limits, _}} ->
            {limits, state}

          {:ok, {%{} = limits, names}} ->
            {limits, %{state | claude_names: Map.put(claude_names(state), instance, names)}}

          {:ok, %{} = limits} ->
            {limits, state}

          _ ->
            {unavailable(checked_at, "probeFailed"), state}
        end

      publish(instance, after_probe(get(instance), probed))
      state
    end)
  end

  # Each Codex and Claude instance is read through its own executable and variables.
  defp probe_instance(instance, checked_at) do
    case driver(instance) do
      "codex" -> Codex.probe(checked_at, instance)
      "claudeAgent" -> Claude.probe(checked_at, instance)
      _acp -> Acp.probe(instance, checked_at)
    end
  end

  # What each enabled Codex instance's login file looks like now (`probe/2` passes
  # over one that is not installed). A managed instance is left out: HAL-C2 signs it
  # in and reads its account itself (`HalC2.Codex.ChatGpt`).
  defp logins do
    for instance <- all(),
        driver(instance) == "codex",
        HalC2.Settings.instance_enabled?(instance, "codex"),
        not HalC2.Codex.ChatGpt.managed?(instance),
        into: %{} do
      path = Path.join(HalC2.Codex.Home.login_dir(instance), "auth.json")

      seen =
        case File.stat(path, time: :posix) do
          {:ok, stat} -> {stat.mtime, stat.size, stat.inode}
          {:error, _} -> :missing
        end

      {instance, seen}
    end
  end

  # ACP agents in `all/0` are enabled already.
  defp probed?(instance) do
    case driver(instance) do
      "codex" ->
        HalC2.Settings.instance_enabled?(instance, "codex") and Codex.installed?(instance)

      "claudeAgent" ->
        HalC2.Settings.instance_enabled?(instance, "claudeAgent") and Claude.installed?(instance)

      _acp ->
        true
    end
  end

  # Codex or Claude for their built-in instance and the ones settings add; nil for an ACP agent.
  defp driver(instance),
    do: Enum.find(@instances, &HalC2.Settings.known_instance?(instance, &1))

  # Codex and Claude with the instances settings add for them, and the enabled ACP
  # agents whose vendors publish quota.
  defp all do
    @instances ++
      Enum.flat_map(@instances, &HalC2.Settings.instances_of/1) ++ Acp.instances()
  end

  defp publish(instance, limits) do
    if limits != get(instance) do
      :ets.insert(__MODULE__, {instance, limits})
      HalC2.Settings.notify_providers()
    end
  end

  # Runs `fun` in a task, so a provider process that dies cannot take this one along.
  defp run(fun, timeout) do
    task = Task.async(fun)

    case Task.yield(task, timeout) || Task.shutdown(task, :brutal_kill) do
      {:ok, result} -> result
      {:exit, reason} -> {:error, reason}
      nil -> {:error, :timeout}
    end
  end

  defp setup_error(instance, detail) do
    {:error,
     %{
       "_tag" => "ProviderSetupError",
       "instanceId" => instance,
       "operation" => "consume-reset-credit",
       "detail" => detail,
       "message" => detail
     }}
  end
end
