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

  A probe that fails keeps the last good windows, unless Codex's saved login has moved to
  another workspace since; `unsupported` (an API key account) replaces them. `HalC2.Environment.providers/0` reads the published limits from ETS, so
  it never waits on a probe, and every change makes clients read the provider list
  again (`HalC2.Settings.notify_providers/0`).

  `provider.consumeResetCredit` redeems a reset credit of a Codex or Claude instance
  here, or a hub account's through `HalC2.UsageLimitSources`. A credit is worth
  something, so each time a user asks spends at most one:

    * An attempt's idempotency key is on disk before the provider is asked, and stays
      until the provider says what came of it. Asking again after a lost answer, or after
      this MC restarted, repeats that attempt. Nothing is ever asked again unprompted.
    * Requests made while an attempt for the same credit was under way get its answer
      rather than an attempt of their own.

  Clients that answer `/usage-limits` themselves see it offered by every provider with
  limits to show (`with_command/2`).
  """

  use GenServer

  require Logger

  alias HalC2.Paths
  alias HalC2.ProviderUsageLimits.{Acp, Claude, ClaudeResetCredits, Codex, Muse}

  @instances ["codex", "claudeAgent"]
  @kind_order %{"session" => 0, "weekly" => 1, "monthly" => 2, "other" => 3}
  @probe_timeout 30_000
  # A redemption asks the provider once and reads the limits up to three times, which
  # `@redeem_timeout` leaves room for after the longest it may wait for its turn. So a
  # request is always answered, and none is acted on after its caller gave up.
  @redeem_wait 60_000
  @redeem_timeout 240_000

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

  @doc "Whether `instance`'s account has no limits of its own to read (an API key, another endpoint)."
  def unsupported?(instance),
    do: match?(%{"unavailable" => %{"reason" => "unsupported"}}, get(instance))

  @doc """
  A provider entry with its published `usageLimits`, the slash commands its CLI
  reported, and the signed-in account's
  email, workspace, type and label on its `auth` (clients merge one account seen on
  several environments by its email and `workspaceId`). A Claude whose last check failed
  says so, and what it shows of its account is what the check before said.
  """
  def put(%{"instanceId" => instance} = entry) do
    entry =
      case get(instance) do
        nil -> entry
        limits -> Map.put(entry, "usageLimits", limits)
      end

    entry = put_commands(entry, lookup({:commands, instance}))

    entry =
      case lookup({:failed, instance}) do
        nil -> entry
        {:kept, checked_at} -> HalC2.Claude.Provider.check_failed(entry, checked_at)
        {:lost, _setup} -> HalC2.Claude.Provider.check_failed(entry, nil)
      end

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
  also has the `message` telling the user how to sign in. `key` tells apart accounts
  with no email, such as two API keys (a short hash, never published); nil for none.
  """
  def remember_account(instance, account, key \\ nil),
    do: GenServer.cast(__MODULE__, {:account, instance, account, key})

  @doc """
  Records that Claude instance `instance` told a check begun at `checked_at` who is signed
  in, under `setup` (`HalC2.Claude.Provider.setup/1`). The account and commands it told
  are recorded next.
  """
  def remember_check(instance, setup, checked_at),
    do: GenServer.cast(__MODULE__, {:checked, instance, setup, checked_at})

  @doc """
  Records the workspace `instance`'s limits were just read for, nil when that is not
  known. Only a short hash of it is kept.
  """
  def remember_workspace(instance, workspace),
    do: GenServer.cast(__MODULE__, {:workspace, instance, workspace_hash(workspace)})

  defp workspace_hash(id) when is_binary(id) and id != "",
    do: binary_part(:crypto.hash(:sha256, id), 0, 8)

  defp workspace_hash(_), do: nil

  @doc """
  The `workspaceId` an account is published with for the provider's own workspace or
  organization `id`: a short hash, the same on every MC and for a hub's account
  (`HalC2.Plugins.Host.workspace_id/1`), so clients tell apart one email's workspaces
  without being sent the provider's id. Nil for no id.
  """
  @spec workspace_id(term) :: String.t() | nil
  def workspace_id(id) do
    with hash when is_binary(hash) <- workspace_hash(id), do: Base.encode16(hash, case: :lower)
  end

  @doc "The `workspaceId` `instance` is published with while `email` is signed in to it, or nil."
  @spec published_workspace(String.t(), String.t() | nil) :: String.t() | nil
  def published_workspace(instance, email) do
    case lookup({:account, instance}) do
      %{"email" => ^email, "workspaceId" => id} -> id
      _ -> nil
    end
  end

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

  @doc """
  When Claude instance `instance` last named an account under the setup it has now, nil if
  it named none.
  """
  def account_checked_at(instance) do
    with {setup, checked_at} <- lookup({:checked, instance}),
         %{} = account when map_size(account) > 0 <- lookup({:account, instance}),
         true <- setup == HalC2.Claude.Provider.setup(instance) do
      checked_at
    else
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

  @doc """
  Probes the given instances and publishes what they report. Always `:ok`: while the
  service is busy past the wait (a redemption reads limits again too), the probe stays
  queued and is made when the service gets to it, and a restarted service probes at boot.
  """
  def refresh(instances \\ nil) do
    instances = if instances, do: Enum.filter(instances, &(&1 in all())), else: all()
    wait = Application.get_env(:hal_c2, :limits_refresh_wait_ms, 60_000)
    GenServer.call(__MODULE__, {:refresh, instances}, wait)
  catch
    :exit, _ -> :ok
  end

  @doc """
  A turn of `instance` on `model` failed at its usage limit, which `resets_at` lifts (nil
  when the provider did not say). The instance's limits are read again at once, off the
  calling process; turns that failed before a read began share it. Until the reset the
  model counts as out of usage (`stopped/2`) whatever that read says.
  """
  def limit_reached(instance, model, resets_at) do
    failed_at = System.monotonic_time()
    GenServer.cast(__MODULE__, {:limit_reached, instance, model, resets_at, failed_at})
  end

  @doc "A turn of `instance` on `model` completed, so an earlier stop at its limit is over."
  def turn_completed(instance, model) do
    if lookup({:stopped, instance, model}),
      do: GenServer.cast(__MODULE__, {:turn_completed, instance, model}),
      else: :ok
  end

  @doc "The limit a turn of `instance` on `model` last stopped at, as a used-up window, or nil."
  def stopped(instance, model), do: lookup({:stopped, instance, model})

  @doc "Every published window, and every limit a turn stopped at (`stopped/2`)."
  def windows do
    Enum.flat_map(:ets.tab2list(__MODULE__), fn
      {{:stopped, _instance, _model}, window} -> [window]
      {instance, %{"windows" => windows}} when is_binary(instance) -> windows
      _ -> []
    end)
  rescue
    ArgumentError -> []
  end

  @doc "Merges a turn's sparse window update (`[ServerProviderUsageWindow]`) into `instance`."
  def update(_instance, []), do: :ok
  def update(instance, windows), do: GenServer.cast(__MODULE__, {:update, instance, windows})

  @doc "Records a `usage/changed` notification of Muse instance `instance` (`Muse`)."
  def muse_event(instance, params),
    do: GenServer.cast(__MODULE__, {:muse_event, instance, params})

  @doc "Merges a Claude `rate_limit_event`'s `rate_limit_info` into `instance`."
  def claude_event(instance, info),
    do: GenServer.cast(__MODULE__, {:claude_event, instance, info})

  @doc "`provider.consumeResetCredit`."
  def consume_reset_credit(%{"sourceId" => _} = input),
    do: HalC2.UsageLimitSources.consume_reset_credit(input)

  # An instance that is off or missing is not probed, so it has no credits to show and a
  # redemption could never be confirmed.
  def consume_reset_credit(%{"instanceId" => instance} = input) do
    driver = driver(instance)

    cond do
      driver != nil and probed?(instance) ->
        # Codex picks the credit itself, so naming one makes no request of its own.
        redeem(instance, driver, if(driver != "codex", do: input["creditId"]))

      driver == nil and
          Enum.any?(HalC2.Environment.providers(), &(&1["instanceId"] == instance)) ->
        setup_error(instance, "This provider does not bank reset credits.")

      true ->
        setup_error(instance, "Provider instance not found.")
    end
  end

  # The time of asking goes along, so the server can tell a request made while another
  # one was under way from one made after its answer.
  defp redeem(instance, driver, credit) do
    request = {:redeem, instance, driver, credit, System.monotonic_time()}
    GenServer.call(__MODULE__, request, @redeem_timeout)
  catch
    :exit, _ -> setup_error(instance, unanswered(driver))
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
  defp signed_in(instance, account, key) do
    with who when who != nil <- identity(account, key) do
      before = lookup({:signed_in, instance})
      :ets.insert(__MODULE__, {{:signed_in, instance}, who})

      if before not in [nil, who] do
        forget_stops(instance)
        HalC2.Plugins.provider_account(instance)
      end
    end
  end

  # The account's email, or for one without (an API key, a cloud provider) its kind and
  # the key's hash, so swapping one API key for another is another account (#2326).
  defp identity(%{"status" => "unauthenticated"}, _key), do: nil
  defp identity(%{"email" => email}, _key) when is_binary(email) and email != "", do: email
  defp identity(%{"type" => type}, nil) when is_binary(type), do: {:type, type}
  defp identity(%{"type" => type}, key) when is_binary(type), do: {:type, type, key}
  defp identity(_account, _key), do: nil

  # --- server --------------------------------------------------------------------

  @impl true
  def init(nil) do
    Process.flag(:trap_exit, true)
    :ets.new(__MODULE__, [:named_table, :protected, read_concurrency: true])
    HalC2.Settings.watch(self())

    {:ok,
     %{
       claude_names: %{},
       redeem_keys: load_attempts(),
       redeemed: %{},
       probed_at: %{},
       providers: provider_settings(HalC2.Settings.settings())
     }, {:continue, :boot}}
  end

  # A process from before settings were watched starts watching them. Settings may be
  # suspended for the same upgrade, so the call waits for the next message.
  @impl true
  def code_change(_old_vsn, state, _extra) do
    unless Map.has_key?(state, :providers), do: send(self(), :watch_settings)

    {:ok,
     state
     |> Map.put_new(:providers, nil)
     |> Map.put_new(:probed_at, %{})
     |> Map.update(:claude_names, %{}, fn
       names when is_map(names) -> names
       nil -> %{}
       name -> %{"claudeAgent" => name}
     end)
     |> upgrade_attempts()}
  end

  # From when attempts were kept in memory only: one key per Codex instance, and before
  # that a single one for the built-in instance.
  defp upgrade_attempts(%{redeemed: _} = state), do: state

  defp upgrade_attempts(state) do
    {key, state} = Map.pop(state, :redeem_key)
    keys = Map.get(state, :redeem_keys) || if(key, do: %{"codex" => key}, else: %{})
    attempts = Map.new(keys, fn {instance, key} -> {{instance, nil}, key} end)
    save_attempts(attempts)
    Map.merge(state, %{redeem_keys: attempts, redeemed: %{}})
  end

  @impl true
  def handle_continue(:boot, state) do
    state = probe(state, all())
    schedule()
    {:noreply, state}
  end

  @impl true
  def handle_call({:refresh, instances}, _from, state),
    do: {:reply, :ok, probe(state, instances)}

  # Calls queued across a hot upgrade, from when only Codex redeemed.
  def handle_call(:consume_codex, from, state),
    do: handle_call({:consume_codex, "codex"}, from, state)

  def handle_call({:consume_codex, instance}, from, state),
    do: handle_call({:redeem, instance, "codex", nil, System.monotonic_time()}, from, state)

  # One redemption at a time.
  def handle_call({:redeem, instance, driver, credit, asked_at}, _from, state) do
    with nil <- answered(state, instance, credit, asked_at),
         nil <- waited_too_long(instance, asked_at),
         {:ok, credit} <- credit(state, instance, driver, credit) do
      {reply, state} = attempt(state, instance, driver, credit)
      answer = {System.monotonic_time(), reply}
      {:reply, reply, put_in(state.redeemed[{instance, credit}], answer)}
    else
      reply -> {:reply, reply, state}
    end
  end

  # The answer of an attempt that was still under way when this request was made: for the
  # credit it names, or for the last one used when it names none.
  defp answered(state, instance, credit, asked_at) do
    answers =
      for {{^instance, used}, {at, _reply} = answer} <- state.redeemed,
          at > asked_at and credit in [nil, used],
          do: answer

    with [_ | _] <- answers, do: answers |> Enum.max() |> elem(1), else: (_ -> nil)
  end

  defp waited_too_long(instance, asked_at) do
    waited = System.monotonic_time() - asked_at

    if System.convert_time_unit(waited, :native, :millisecond) > @redeem_wait,
      do: setup_error(instance, "HAL-C2 was busy, so no credit was used. Try again.")
  end

  # Codex picks the credit itself. Claude is told which of the offered ones to use; an
  # attempt whose answer was lost comes first, though its credit may no longer be offered.
  defp credit(_state, _instance, "codex", _credit), do: {:ok, nil}

  defp credit(state, instance, "claudeAgent", credit) do
    banked = (get(instance) || %{})["resetCredits"] || %{}
    offered = Enum.map(banked["options"] || [], & &1["creditId"])
    pending = for {{^instance, credit}, _key} when credit != nil <- state.redeem_keys, do: credit

    cond do
      credit == nil and pending != [] -> {:ok, hd(pending)}
      credit == nil and banked["nextCreditId"] != nil -> {:ok, banked["nextCreditId"]}
      credit != nil and credit in (pending ++ offered) -> {:ok, credit}
      true -> setup_error(instance, unconfirmed("noCredit", "claudeAgent"))
    end
  end

  # The key is saved before the provider is asked. Only an outcome clears it, once the
  # limits were read again: if this process dies before that, nobody was told.
  defp attempt(state, instance, driver, credit) do
    key = state.redeem_keys[{instance, credit}] || HalC2.Environment.uuid4()
    attempts = Map.put(state.redeem_keys, {instance, credit}, key)

    case save_attempts(attempts) do
      :ok ->
        state = %{state | redeem_keys: attempts}

        case run(fn -> consume(driver, key, credit, instance) end, 45_000) do
          {:ok, outcome} ->
            {reply, state} = confirm(state, instance, driver, outcome)
            {reply, forget(state, {instance, credit})}

          {:refused, message} ->
            {setup_error(instance, message), state}

          {:error, reason} ->
            Logger.warning("#{name(driver)} reset credit answer lost: #{inspect(reason)}")
            {setup_error(instance, unanswered(driver)), state}
        end

      {:error, reason} ->
        Logger.warning("Reset credit attempt not saved: #{inspect(reason)}")

        {setup_error(instance, "HAL-C2 could not save the attempt, so no credit was used."),
         state}
    end
  end

  defp consume("codex", key, _credit, instance), do: Codex.consume(key, instance)

  defp consume("claudeAgent", key, credit, instance),
    do: ClaudeResetCredits.consume(key, credit, instance)

  # A key that stays on disk by mistake is harmless: the provider answers its attempt again.
  defp forget(state, attempt) do
    attempts = Map.delete(state.redeem_keys, attempt)
    save_attempts(attempts)
    %{state | redeem_keys: attempts}
  end

  # A reset is reported once the limits were read again. The windows shown until then are
  # known to be stale, so a read that fails is repeated, twice at most.
  defp confirm(state, instance, driver, outcome) do
    if outcome == "reset", do: forget_stops(instance)

    waits =
      if outcome == "reset",
        do: Application.get_env(:hal_c2, :reset_confirm_waits_ms, [1_000, 2_000]),
        else: []

    before = (get(instance) || %{})["checkedAt"]

    case read_again(state, instance, before, waits) do
      {true, state} -> {{:ok, %{"outcome" => outcome}}, state}
      {false, state} -> {setup_error(instance, unconfirmed(outcome, driver)), state}
    end
  end

  defp read_again(state, instance, before, waits) do
    state = probe(state, [instance])
    now = get(instance)

    read? =
      now != nil and now["checkedAt"] != before and
        get_in(now, ["unavailable", "reason"]) != "probeFailed"

    case {read?, waits} do
      {false, [wait | waits]} ->
        Process.sleep(wait)
        read_again(state, instance, before, waits)

      _ ->
        {read?, state}
    end
  end

  # Only a redemption that reset the limit needs its new limits confirmed; a refused one
  # says why, since nothing was applied.
  defp unconfirmed("alreadyRedeemed", _driver), do: "That credit was already redeemed."
  defp unconfirmed("nothingToReset", _driver), do: "Nothing to reset right now."
  defp unconfirmed("noCredit", _driver), do: "No reset credit left."

  defp unconfirmed(_, driver) do
    "The reset was applied, but #{name(driver)} could not confirm the new limits. " <>
      "Refresh to check."
  end

  defp unanswered(driver) do
    "#{name(driver)} did not say whether the reset credit was used. Check your limits first; " <>
      "using it again repeats this attempt and spends no second credit."
  end

  defp name("codex"), do: "Codex"
  defp name("claudeAgent"), do: "Claude"

  # The attempts no provider has answered yet, as `[instance, credit, key]` rows.
  defp attempts_file, do: Path.join(Paths.data_dir(), "reset-credit-attempts.json")

  # The MC's own data directory; nothing from a request is part of the path.
  # sobelow_skip ["Traversal.FileModule"]
  defp save_attempts(attempts) do
    rows = for {{instance, credit}, key} <- attempts, do: [instance, credit, key]

    with :ok <- File.mkdir_p(Paths.data_dir()),
         do: Paths.write_replace(attempts_file(), JSON.encode!(rows), 0o600)
  end

  # The MC's own file, under its data directory.
  # sobelow_skip ["Traversal.FileModule"]
  defp load_attempts do
    with {:ok, content} <- File.read(attempts_file()),
         {:ok, rows} when is_list(rows) <- JSON.decode(content) do
      for [instance, credit, key] when is_binary(instance) and is_binary(key) <- rows,
          into: %{},
          do: {{instance, credit}, key}
    else
      {:error, :enoent} ->
        %{}

      _ ->
        Logger.warning("The unanswered reset credit attempts could not be read.")
        %{}
    end
  end

  @impl true
  def handle_cast({:account, instance, account, key}, state) do
    if lookup({:account, instance}) != account do
      :ets.insert(__MODULE__, {{:account, instance}, account})
      HalC2.Settings.notify_providers()
    end

    # Outside the check: another API key leaves the published account as it was.
    signed_in(instance, account, key)
    {:noreply, state}
  end

  # A cast queued across a hot upgrade, from before accounts carried a key.
  def handle_cast({:account, instance, account}, state),
    do: handle_cast({:account, instance, account, nil}, state)

  # What the instance listed under another setup went with it.
  def handle_cast({:checked, instance, setup, checked_at}, state) do
    :ets.insert(__MODULE__, {{:checked, instance}, {setup, checked_at}})
    HalC2.Claude.Provider.forget_other_setups(instance, setup)
    failed(instance, nil)
    {:noreply, state}
  end

  def handle_cast({:workspace, instance, hash}, state) do
    :ets.insert(__MODULE__, {{:workspace, instance}, hash})
    {:noreply, state}
  end

  def handle_cast({:commands, instance, value}, state) do
    if lookup({:commands, instance}) != value do
      :ets.insert(__MODULE__, {{:commands, instance}, value})
      HalC2.Settings.notify_providers()
    end

    {:noreply, state}
  end

  def handle_cast({:update, instance, windows}, state) do
    publish(instance, merge(get(instance), windows, HalC2.Orchestration.Entities.now()))
    {:noreply, state}
  end

  # Each thread's CLI tells of the one account, so an older observation may come last. The
  # tier is the plan, shown as the account's label.
  def handle_cast({:muse_event, instance, params}, state) do
    observed = params["observedAtMs"] || 0
    windows = Muse.windows(params)

    if windows != [] and instance in Muse.instances() and
         observed >= (lookup({:observed, instance}) || 0) do
      :ets.insert(__MODULE__, {{:observed, instance}, observed})
      account = if is_binary(params["tier"]), do: %{"label" => params["tier"]}, else: %{}
      {:noreply, state} = handle_cast({:account, instance, account, nil}, state)
      handle_cast({:update, instance, windows}, state)
    else
      {:noreply, state}
    end
  end

  def handle_cast({:limit_reached, instance, model, resets_at, failed_at}, state) do
    if iso(resets_at) do
      window = %{"id" => "stopped", "usedPercent" => 100, "resetsAt" => resets_at}

      if stopped(instance, model) != window do
        :ets.insert(__MODULE__, {{:stopped, instance, model}, window})
        HalC2.Settings.notify_providers()
      end
    end

    probed_at = state.probed_at[instance]

    if instance in all() and (probed_at == nil or probed_at < failed_at),
      do: {:noreply, probe(state, [instance])},
      else: {:noreply, state}
  end

  def handle_cast({:turn_completed, instance, model}, state) do
    :ets.delete(__MODULE__, {:stopped, instance, model})
    HalC2.Settings.notify_providers()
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

  # A Claude check that could not say who is signed in. What the last one said stays, as
  # last known, while the setup that decided it stands (#1372); under another setup it is
  # someone else's, and only the failure is left to show. That is told once, so what turns
  # report from then on stays. A version of the MC that kept no setup left an account to go
  # on showing, and nothing to compare it by.
  defp check_failed(instance, state) do
    setup = HalC2.Claude.Provider.setup(instance)

    case {lookup({:checked, instance}), lookup({:account, instance}), get(instance)} do
      {{^setup, checked_at}, _account, _limits} ->
        failed(instance, {:kept, checked_at})
        state

      {nil, %{}, %{"checkedAt" => checked_at}} ->
        failed(instance, {:kept, checked_at})
        state

      _ ->
        if lookup({:failed, instance}) == {:lost, setup},
          do: state,
          else: forget_account(instance, setup, state)
    end
  end

  defp forget_account(instance, setup, state) do
    for key <- [:checked, :account, :commands], do: :ets.delete(__MODULE__, {key, instance})
    :ets.delete(__MODULE__, instance)
    HalC2.Claude.Provider.forget_other_setups(instance, setup)
    failed(instance, {:lost, setup})
    %{state | claude_names: Map.delete(claude_names(state), instance)}
  end

  # How the last check of a Claude instance failed, nil when it did not.
  defp failed(instance, how) do
    if lookup({:failed, instance}) != how do
      if how,
        do: :ets.insert(__MODULE__, {{:failed, instance}, how}),
        else: :ets.delete(__MODULE__, {:failed, instance})

      HalC2.Settings.notify_providers()
    end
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
    Enum.each(changed, &forget_stops/1)
    forget_reported(changed)
    affected = for id <- all(), id in changed or HalC2.Acp.driver(id) in changed, do: id
    state = %{state | providers: now}
    {:noreply, if(changed == [], do: state, else: probe(state, affected))}
  end

  def handle_info(:watch_settings, state) do
    HalC2.Settings.watch(self())
    {:noreply, %{state | providers: provider_settings(HalC2.Settings.settings())}}
  end

  def handle_info(_other, state), do: {:noreply, state}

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

  # Turns that stopped on another account, or before a reset was redeemed, say nothing of
  # the usage left now.
  defp forget_stops(instance) do
    if :ets.select_delete(__MODULE__, [{{{:stopped, instance, :_}, :_}, [], [true]}]) > 0,
      do: HalC2.Settings.notify_providers()
  end

  # What Muse reported may be another account's under the new settings, and nothing can be
  # asked: its limits show again once a thread reports them.
  defp forget_reported(changed) do
    for instance <- :ets.select(__MODULE__, [{{{:observed, :"$1"}, :_}, [], [:"$1"]}]),
        instance in changed or "muse" in changed do
      for key <- [{:observed, instance}, {:account, instance}, instance],
          do: :ets.delete(__MODULE__, key)

      HalC2.Settings.notify_providers()
    end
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
    reported = Muse.instances()

    # Limits of a provider that was disabled or went missing are not shown.
    for instance <- published(),
        instance not in reported,
        instance not in all or not probed?(instance) do
      :ets.delete(__MODULE__, instance)
      HalC2.Settings.notify_providers()
    end

    # Its probed bucket name and pending redemption go too, so a later instance
    # reusing the id never acts under the previous account's.
    kept = fn attempts -> Map.filter(attempts, fn {{id, _credit}, _} -> id in all end) end
    attempts = kept.(state.redeem_keys)
    if attempts != state.redeem_keys, do: save_attempts(attempts)

    state = %{
      state
      | claude_names: Map.take(claude_names(state), all),
        probed_at: Map.merge(state.probed_at, Map.new(instances, &{&1, System.monotonic_time()})),
        redeem_keys: attempts,
        redeemed: kept.(state.redeemed)
    }

    probes =
      for instance <- instances, probed?(instance) do
        {instance, Task.async(fn -> probe_instance(instance, checked_at) end)}
      end

    results = Task.yield_many(Enum.map(probes, &elem(&1, 1)), @probe_timeout)

    Enum.zip(probes, results)
    |> Enum.reduce(state, fn {{instance, task}, {_, result}}, state ->
      if result == nil, do: Task.shutdown(task, :brutal_kill)

      state =
        if driver(instance) == "claudeAgent" and not answered?(result),
          do: check_failed(instance, state),
          else: state

      {probed, state} =
        case result do
          # A failed read keeps the bucket name the last good one saw.
          {:ok, {%{"unavailable" => %{"reason" => "probeFailed"}} = limits, _}} ->
            {limits, state}

          {:ok, {%{} = limits, :unanswered}} ->
            {limits, state}

          {:ok, {%{} = limits, names}} ->
            {limits, %{state | claude_names: Map.put(claude_names(state), instance, names)}}

          {:ok, %{} = limits} ->
            {limits, state}

          _ ->
            {unavailable(checked_at, "probeFailed"), state}
        end

      publish(instance, after_probe(last_good(instance, probed), probed))
      state
    end)
  end

  # Whether a Claude check ended with Claude saying who is signed in.
  defp answered?({:ok, {_limits, names}}), do: names != :unanswered
  defp answered?(_result), do: false

  # What a failed check may keep showing: nothing once the login moved to another
  # workspace, whose limits are its own. Told once, so what its turns report stays.
  defp last_good(instance, %{"unavailable" => %{"reason" => "probeFailed"}}) do
    read_for = lookup({:workspace, instance})
    now = if read_for, do: workspace_hash(Codex.login_workspace(instance))

    if now in [nil, read_for] do
      get(instance)
    else
      :ets.delete(__MODULE__, {:workspace, instance})
      nil
    end
  end

  defp last_good(instance, _probed), do: get(instance)

  # Each Codex and Claude instance is read through its own executable and variables.
  defp probe_instance(instance, checked_at) do
    case driver(instance) do
      "codex" -> Codex.probe(checked_at, instance)
      "claudeAgent" -> Claude.probe(checked_at, instance)
      _acp -> Acp.probe(instance, checked_at)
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
      {:exit, _reason} -> {:error, :crashed}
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
