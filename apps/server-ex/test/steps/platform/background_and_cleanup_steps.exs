defmodule HalC2.Steps.Platform.BackgroundAndCleanup do
  import HalC2.Test.Shell, only: [sh: 1]
  @moduledoc "Steps for features/mc/platform/background-and-cleanup.feature."
  use Cucumber.StepDefinition
  import ExUnit.Assertions

  alias HalC2.BackgroundPolicy
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.World

  @presets %{
    "performance" => %{fetch: 15_000, health: 60_000},
    "balanced" => %{fetch: 30_000, health: 300_000},
    "battery-saver" => %{fetch: 0, health: 900_000}
  }
  @pause_flags ~w(pauseWhenHostLocked pauseWhenHostLowPower pauseWhenClientLowPower pauseWhenOnBattery)

  # --- helpers ---------------------------------------------------------------------

  # The policy, with the test process told of each change (`await_policy/2`).
  defp policy(context) do
    Mc.ensure(HalC2.Settings)
    Mc.ensure(BackgroundPolicy)

    if context[:following_policy] do
      context
    else
      {:ok, _} = BackgroundPolicy.subscribe(self())
      Map.put(context, :following_policy, true)
    end
  end

  # The first policy satisfying `fun`: the current one, or the next change that does.
  defp await_policy(fun, timeout \\ 2_000) do
    snapshot = BackgroundPolicy.snapshot()
    if fun.(snapshot), do: snapshot, else: await_policy_change(fun, timeout, snapshot)
  end

  defp await_policy_change(fun, timeout, last) do
    receive do
      {:hal_c2_background_policy, _mc, snapshot} ->
        if fun.(snapshot), do: snapshot, else: await_policy_change(fun, timeout, snapshot)
    after
      timeout -> flunk("the background policy did not change as expected: #{inspect(last)}")
    end
  end

  defp profile(profile),
    do: World.merge_settings(%{"backgroundActivity" => %{"profile" => profile}})

  defp scope(cwd), do: %{"type" => "vcs-status", "cwd" => cwd}

  # Reports a client's activity over socket `name` and waits until its lease holds `fields`.
  defp report(context, fields, name \\ "default") do
    context = policy(context)

    lease =
      Map.merge(
        %{
          "clientId" => "tab-1",
          "clientKind" => "web",
          "visible" => true,
          "focused" => true,
          "recentlyInteracted" => false,
          "appState" => "active",
          "scopes" => [scope("/repo")],
          "observedAt" => World.iso_from_now(0)
        },
        fields
      )

    {_, context} = World.call!(context, "server.reportClientActivity", lease, name)
    expected = Map.drop(lease, ["observedAt", "ttlMs"])

    await_policy(fn %{"leases" => leases} ->
      Enum.any?(leases, &(Map.take(&1, Map.keys(expected)) == expected))
    end)

    context
  end

  defp host_power(context, fields) do
    snapshot =
      Map.merge(
        %{
          "source" => "electron-main",
          "idle" => "false",
          "idleSeconds" => 0,
          "locked" => "false",
          "suspended" => false,
          "onBattery" => "false",
          "lowPowerMode" => "false",
          "thermalState" => "nominal",
          "stale" => false,
          "updatedAt" => World.iso_from_now(0)
        },
        fields
      )

    # Over a socket of its own: a client following the policy reads its frames from the
    # socket it follows on, and the call's wait for its reply skips (drops) a push that
    # lands before it.
    {_, context} =
      World.call!(policy(context), "server.reportHostPowerState", snapshot, "host-reporter")

    await_policy(&(&1["hostPower"] == snapshot))
    context
  end

  defp duration("never"), do: 0

  defp duration(text) do
    case Regex.run(~r/^(\d+)? ?(second|minute|hour)s?$/, text) do
      [_, "", unit] -> unit_ms(unit)
      [_, n, unit] -> String.to_integer(n) * unit_ms(unit)
      _ -> flunk("unknown duration #{inspect(text)}")
    end
  end

  defp unit_ms("second"), do: 1_000
  defp unit_ms("minute"), do: 60_000
  defp unit_ms("hour"), do: 3_600_000

  # A checkout with an origin and a second clone that pushes to it, watched by the
  # MC (`HalC2.Vcs.Watch`) for the test process.
  defp watched_checkout(context) do
    for {name, spec} <- [
          {HalC2.Vcs.Registry, {Registry, keys: :unique, name: HalC2.Vcs.Registry}},
          {HalC2.Vcs.Supervisor,
           {DynamicSupervisor, name: HalC2.Vcs.Supervisor, strategy: :one_for_one}}
        ],
        do: Mc.ensure(Supervisor.child_spec(spec, id: name))

    seed = World.git_repo(context, "seed")
    origin = Path.join(Mc.tmp_dir(context.mc, "origin"), "repo.git")
    World.git!(seed, ["clone", "-q", "--bare", seed, origin])
    checkout = Path.join(Mc.tmp_dir(context.mc, "checkout"), "repo")
    pusher = Path.join(Mc.tmp_dir(context.mc, "pusher"), "repo")
    World.git!(seed, ["clone", "-q", origin, checkout])
    World.git!(seed, ["clone", "-q", origin, pusher])
    World.git!(pusher, ~w(config user.email hal-c2@example.com))
    World.git!(pusher, ~w(config user.name HAL-C2))

    %{"_tag" => "snapshot"} = HalC2.Vcs.Watch.subscribe(checkout, self())
    [{watch, _}] = Registry.lookup(HalC2.Vcs.Registry, checkout)
    Map.put(context, :checkout, %{path: checkout, pusher: pusher, watch: watch})
  end

  # Someone pushes to the checkout's origin; the MC's next fetch would see it.
  defp push_upstream(%{checkout: %{pusher: pusher}}) do
    File.write!(Path.join(pusher, "upstream.txt"), "new\n")
    World.git!(pusher, ~w(add upstream.txt))
    World.git!(pusher, ~w(commit -q -m upstream))
    World.git!(pusher, ~w(push -q origin main))
    World.git!(pusher, ~w(rev-parse HEAD))
  end

  # Fires the watcher's fetch timer now, as if its interval had passed, and waits
  # until the fetch it runs off its process has landed.
  defp fire_fetch(%{checkout: %{watch: watch}}) do
    send(watch, :fetch)
    _ = HalC2.Test.VcsWatch.settle(watch)
    :ok
  end

  defp artifacts_dir(context) do
    dir = Path.join(context.mc.home, "browser-artifacts")
    File.mkdir_p!(dir)
    dir
  end

  defp artifact(context, name, days_old) do
    path = Path.join(artifacts_dir(context), name)
    File.write!(path, "png")
    File.touch!(path, System.os_time(:second) - days_old * 86_400)
    path
  end

  defp cleanup_timer_ms do
    ref = :sys.get_state(HalC2.StorageCleanup).timer
    assert is_reference(ref), "no sweep is scheduled"
    Process.read_timer(ref)
  end

  defp fire_sweep do
    send(HalC2.StorageCleanup, :tick)
    _ = :sys.get_state(HalC2.StorageCleanup)
    :ok
  end

  # --- presets -----------------------------------------------------------------------

  step "the background activity profile is {string}", %{args: [name]} = context do
    context = policy(context)
    profile(name)
    assert BackgroundPolicy.settings()["profile"] == name
    context
  end

  step "a custom background profile based on {string} with git fetch every minute",
       %{args: [base]} = context do
    context = policy(context)

    World.merge_settings(%{
      "backgroundActivity" => %{
        "profile" => "custom",
        "baseProfile" => base,
        "overrides" => %{"automaticGitFetchInterval" => 60_000}
      }
    })

    Map.put(context, :base_profile, base)
  end

  # The watcher of a checkout schedules its next fetch this far ahead.
  step ~r/^git fetches run every (?<every>.+)$/, %{args: [every]} = context do
    ms = duration(every)
    assert BackgroundPolicy.settings()["automaticGitFetchInterval"] == ms

    if ms > 0 do
      context = watched_checkout(context)
      assert {:fetch, timer} = :sys.get_state(context.checkout.watch).timer
      left = Process.read_timer(timer)
      assert left <= ms and left > ms - 2_000
      context
    else
      context
    end
  end

  step ~r/^provider health refreshes every (?<every>.+)$/, %{args: [every]} = context do
    assert HalC2.ProviderUsageLimits.interval() == duration(every)
    context
  end

  # Each constraint alone, with a client in front wanting a checkout's status.
  step ~r/^background work pauses when (?<when>.+)$/, %{args: [pauses]} = context do
    expected =
      case pauses do
        "the host is locked" ->
          [:host_locked]

        "the host is locked or low on power, or the client is low power" ->
          [:host_locked, :host_low_power, :client_low_power]

        "locked, low power on either side, or on battery" ->
          [:host_locked, :host_low_power, :client_low_power, :host_battery, :client_unplugged]
      end

    conditions = [
      none: {%{}, %{}},
      host_locked: {%{"locked" => "true"}, %{}},
      host_low_power: {%{"lowPowerMode" => "true"}, %{}},
      host_battery: {%{"onBattery" => "true"}, %{}},
      client_low_power: {%{}, %{"lowPowerMode" => "true"}},
      client_unplugged: {%{}, %{"batteryState" => "unplugged"}}
    ]

    Enum.reduce(conditions, context, fn {name, {host, client}}, context ->
      context =
        context
        |> host_power(host)
        |> report(Map.merge(%{"lowPowerMode" => "false", "batteryState" => "charging"}, client))

      assert BackgroundPolicy.run_scope_work?(scope("/repo")) == name not in expected,
             "with #{name}, work should #{if name in expected, do: "pause", else: "run"}"

      context
    end)
  end

  step "the other values come from {string}", %{args: [base]} = context do
    settings = BackgroundPolicy.settings()
    assert settings["profile"] == base
    assert HalC2.ProviderUsageLimits.interval() == @presets[base].health

    base_settings = BackgroundPolicy.settings(%{"backgroundActivity" => %{"profile" => base}})
    assert Map.take(settings, @pause_flags) == Map.take(base_settings, @pause_flags)
    refute settings["automaticGitFetchInterval"] == @presets[base].fetch
    context
  end

  # --- leases ---------------------------------------------------------------------------

  step "a client in front reports it shows a checkout's status", context do
    context = watched_checkout(context)
    report(context, %{"scopes" => [scope(context.checkout.path)]})
  end

  step "the MC refreshes that checkout's git status periodically", context do
    path = context.checkout.path
    assert {:fetch, timer} = :sys.get_state(context.checkout.watch).timer
    assert Process.read_timer(timer) > 0
    pushed = push_upstream(context)
    fire_fetch(context)
    assert_receive {:hal_c2_vcs, ^path, %{"_tag" => "remoteUpdated", "remote" => remote}}
    assert remote["behindCount"] == 1
    assert World.git!(path, ~w(rev-parse origin/main)) == pushed
    context
  end

  step "no client reports it shows a checkout", context do
    context = context |> policy() |> watched_checkout()
    assert BackgroundPolicy.snapshot()["leases"] == []
    context
  end

  step "the MC does not poll that checkout's git status", context do
    path = context.checkout.path
    before = World.git!(path, ~w(rev-parse origin/main))
    push_upstream(context)
    fire_fetch(context)
    assert World.git!(path, ~w(rev-parse origin/main)) == before
    refute_received {:hal_c2_vcs, ^path, %{"_tag" => "remoteUpdated"}}
    context
  end

  # Time moves on by shifting the lease's clock back; the policy reads the wall clock.
  step "a client reported activity with the default lease 46 seconds ago and did not renew it",
       context do
    context = report(context, %{})
    assert BackgroundPolicy.run_scope_work?(scope("/repo"))

    :sys.replace_state(BackgroundPolicy, fn state ->
      leases =
        Map.new(state.leases, fn {key, lease} ->
          {key,
           %{lease | expires_ms: lease.expires_ms - 46_000, updated_ms: lease.updated_ms - 46_000}}
        end)

      %{state | leases: leases}
    end)

    context
  end

  step "the MC treats that client as gone for background work", context do
    refute BackgroundPolicy.run_scope_work?(scope("/repo"))
    snapshot = BackgroundPolicy.snapshot()
    assert snapshot["leases"] == []
    assert snapshot["activeForegroundLeaseCount"] == 0
    context
  end

  step "a client reports activity with a ten-minute lease", context do
    report(context, %{"ttlMs" => 600_000})
  end

  step "the MC holds the lease for two minutes at most", context do
    [lease] = BackgroundPolicy.snapshot()["leases"]
    {:ok, updated, _} = DateTime.from_iso8601(lease["updatedAt"])
    {:ok, expires, _} = DateTime.from_iso8601(lease["expiresAt"])
    assert DateTime.diff(expires, updated, :millisecond) == 120_000
    context
  end

  step "one connection reports activity for twenty different client views", context do
    Enum.reduce(1..20, context, &report(&2, %{"clientId" => "view-#{&1}"}))
  end

  step "the MC holds at most sixteen leases for it", context do
    leases = BackgroundPolicy.snapshot()["leases"]
    assert length(leases) == 16
    assert leases |> Enum.map(& &1["rpcClientId"]) |> Enum.uniq() |> length() == 1
    # The newest views stay.
    assert Enum.any?(leases, &(&1["clientId"] == "view-20"))
    context
  end

  step "a client holds activity leases", context do
    context
    |> report(%{"clientId" => "tab-1"})
    |> report(%{"clientId" => "tab-2", "scopes" => [scope("/other")]})
  end

  step "its socket closes", context do
    client = World.client(context)
    :ok = Mint.HTTP.close(client.conn) |> then(fn {:ok, _} -> :ok end)
    Map.update!(context, :clients, &Map.delete(&1, "default"))
  end

  step "its leases end at once", context do
    await_policy(&(&1["leases"] == []), 1_000)
    refute BackgroundPolicy.run_scope_work?(scope("/repo"))
    context
  end

  step "a client in the background shows a checkout", context do
    report(context, %{
      "visible" => false,
      "focused" => false,
      "appState" => "background"
    })
  end

  step "the MC still refreshes that checkout", context do
    assert BackgroundPolicy.snapshot()["activeForegroundLeaseCount"] == 0
    assert BackgroundPolicy.run_scope_work?(scope("/repo"))
    context
  end

  # The desktop's power report, as the common power step sends it, with the
  # host under strain: its thermal state serious or critical, or suspended.
  step ~r/^the host reports (?:its thermal state is (?<thermal>serious|critical)|it is suspended)$/,
       %{args: [thermal]} = context do
    policy = Mc.ensure(BackgroundPolicy)
    :erlang.trace(policy, true, [:receive])

    snapshot = %{
      "source" => "desktop",
      "idle" => "false",
      "idleSeconds" => 0,
      "locked" => "false",
      "suspended" => thermal == nil,
      "onBattery" => "false",
      "lowPowerMode" => "false",
      "thermalState" => thermal || "nominal",
      "stale" => false,
      "updatedAt" => World.iso_from_now(0)
    }

    {nil, context} = World.call!(context, "server.reportHostPowerState", snapshot)
    assert_receive {:trace, ^policy, :receive, {:"$gen_cast", {:power, ^snapshot}}}, 2_000
    assert BackgroundPolicy.snapshot()["hostPower"] == snapshot
    context
  end

  # "the host reports it is locked" is the common power step.
  step "a client in front shows a checkout and provider status", context do
    context =
      report(context, %{"scopes" => [scope("/repo"), %{"type" => "provider-status"}]})

    assert BackgroundPolicy.run_scope_work?(scope("/repo"))
    assert HalC2.ProviderUsageLimits.wanted?()
    context
  end

  step "the MC pauses periodic git and provider refreshes", context do
    refute BackgroundPolicy.run_scope_work?(scope("/repo"))
    refute HalC2.ProviderUsageLimits.wanted?()
    refute BackgroundPolicy.snapshot()["shouldRunOpportunisticWork"]
    context
  end

  step "a client shows a checkout but its window is not focused", context do
    report(context, %{
      "visible" => true,
      "focused" => false,
      "recentlyInteracted" => false
    })
  end

  step "the user has not touched it recently", context do
    assert [%{"visible" => true, "focused" => false, "recentlyInteracted" => false}] =
             BackgroundPolicy.snapshot()["leases"]

    context
  end

  step "the MC does no periodic work for that checkout", context do
    assert BackgroundPolicy.snapshot()["activeForegroundLeaseCount"] == 0
    refute BackgroundPolicy.run_scope_work?(scope("/repo"))
    context
  end

  step "the user interacts with the client again", context do
    report(context, %{
      "visible" => true,
      "focused" => false,
      "recentlyInteracted" => true
    })
  end

  step "the MC resumes refreshing that checkout", context do
    assert BackgroundPolicy.snapshot()["activeForegroundLeaseCount"] == 1
    assert BackgroundPolicy.run_scope_work?(scope("/repo"))
    context
  end

  step "a client in front shows a checkout", context do
    context = report(context, %{})
    assert BackgroundPolicy.run_scope_work?(scope("/repo"))
    context
  end

  step ~r/^the client reports (?<state>low power mode, with pausing on|being unplugged, with pausing on)$/,
       %{args: [state]} = context do
    {override, lease} =
      case state do
        "low power mode, with pausing on" ->
          {%{"pauseWhenClientLowPower" => true}, %{"lowPowerMode" => "true"}}

        "being unplugged, with pausing on" ->
          {%{"pauseWhenOnBattery" => true}, %{"batteryState" => "unplugged"}}
      end

    World.merge_settings(%{
      "backgroundActivity" => %{
        "profile" => "custom",
        "baseProfile" => "balanced",
        "overrides" => override
      }
    })

    report(context, lease)
  end

  step "the MC does no periodic work for that checkout on its behalf", context do
    refute BackgroundPolicy.run_scope_work?(scope("/repo"))
    context
  end

  step "the host's last power report is too old to trust", context do
    host_power(context, %{
      "locked" => "true",
      "suspended" => true,
      "onBattery" => "true",
      "lowPowerMode" => "true",
      "thermalState" => "critical",
      "stale" => true
    })
  end

  step "the MC keeps refreshing that checkout", context do
    assert BackgroundPolicy.snapshot()["hostPower"]["stale"] == true
    assert BackgroundPolicy.snapshot()["shouldRunOpportunisticWork"]
    assert BackgroundPolicy.run_scope_work?(scope("/repo"))
    context
  end

  step "the host reported it is locked", context do
    at = World.iso_from_now(0)
    context = host_power(context, %{"locked" => "true", "updatedAt" => at})
    Map.put(context, :accepted_power_at, at)
  end

  step "an older report that says it is unlocked arrives afterwards", context do
    policy = Mc.ensure(BackgroundPolicy)
    :erlang.trace(policy, true, [:receive])

    older = %{
      "source" => "electron-main",
      "idle" => "false",
      "idleSeconds" => 0,
      "locked" => "false",
      "suspended" => false,
      "onBattery" => "false",
      "lowPowerMode" => "false",
      "thermalState" => "nominal",
      "stale" => false,
      # A minute before the accepted report, whenever this step runs.
      "updatedAt" =>
        context.accepted_power_at
        |> DateTime.from_iso8601()
        |> elem(1)
        |> DateTime.add(-60)
        |> DateTime.to_iso8601()
    }

    {nil, context} = World.call!(context, "server.reportHostPowerState", older, "host-reporter")
    assert_receive {:trace, ^policy, :receive, {:"$gen_cast", {:power, ^older}}}, 2_000
    _ = :sys.get_state(policy)
    context
  end

  step "the MC still treats the host as locked", context do
    power = BackgroundPolicy.snapshot()["hostPower"]
    assert power["locked"] == "true"
    assert power["updatedAt"] == context.accepted_power_at
    context = report(context, %{})
    refute BackgroundPolicy.run_scope_work?(scope("/repo"))
    context
  end

  # --- reading and following the policy ------------------------------------------------

  step "a client asks for the background policy", context do
    context = report(context, %{})
    {policy, context} = World.call!(context, "server.getBackgroundPolicy")
    Map.put(context, :policy, policy)
  end

  step "it receives the host's power state, the active client leases and whether background work may run",
       context do
    assert %{
             "hostPower" => %{"source" => "unknown", "onBattery" => "unknown"},
             "leases" => [%{"clientId" => "tab-1", "expiresAt" => _}],
             "activeForegroundLeaseCount" => 1,
             "activeScopeKeys" => ["vcs-status:/repo"],
             "shouldRunOpportunisticWork" => true
           } = context.policy

    context
  end

  step "a client follows the background policy", context do
    context = policy(context)
    shape = %{"type" => "backgroundPolicy", "mc" => Atom.to_string(node())}
    client = Mc.sub(World.client(context), 31, shape)
    {frame, client} = Mc.await(client, &(&1["t"] == "backgroundPolicy" and &1["id"] == 31))
    assert frame["policy"]["hostPower"]["onBattery"] == "unknown"
    World.put_client(context, client)
  end

  step "the host goes onto battery", context do
    host_power(context, %{"onBattery" => "true"})
  end

  step "the client receives the new policy", context do
    {frame, client} =
      Mc.await(
        World.client(context),
        &(&1["t"] == "backgroundPolicy" and &1["policy"]["hostPower"]["onBattery"] == "true")
      )

    assert frame["id"] == 31
    assert frame["policy"]["hostPower"]["source"] == "electron-main"
    World.put_client(context, client)
  end

  # A Linux host whose power supplies are fake: mains "AC" (online) and battery "BAT0".
  step "an MC started without the desktop app", context do
    dir = Mc.tmp_dir(context.mc, "power_supply")

    for {name, type, online} <- [{"AC", "Mains", "1"}, {"BAT0", "Battery", nil}] do
      File.mkdir_p!(Path.join(dir, name))
      File.write!(Path.join([dir, name, "type"]), type <> "\n")
      if online, do: File.write!(Path.join([dir, name, "online"]), online <> "\n")
    end

    World.put_app_env(:power_supply_dir, dir)
    World.put_app_env(:os_type, {:unix, :linux})
    context = policy(context)

    await_policy(&match?(%{"source" => "node-linux", "onBattery" => "false"}, &1["hostPower"]))
    Map.put(context, :power_supply_dir, dir)
  end

  # The MC reads its power supplies every 30 seconds; the read is fired now.
  step "the laptop it runs on switches to battery", context do
    File.write!(Path.join([context.power_supply_dir, "AC", "online"]), "0\n")
    send(BackgroundPolicy, :probe_power)
    context
  end

  step "the MC's background policy sees the host on battery", context do
    await_policy(&match?(%{"source" => "node-linux", "onBattery" => "true"}, &1["hostPower"]))
    # Under battery-saver that pauses background work.
    profile("battery-saver")
    context = report(context, %{})
    refute BackgroundPolicy.run_scope_work?(scope("/repo"))
    context
  end

  # --- sweeps --------------------------------------------------------------------------

  step "it sweeps storage after about a minute", context do
    World.provider_services()
    World.merge_settings(%{"storageCleanup" => %{"browserArtifactsAfterDays" => 3}})
    old = artifact(context, "old.png", 4)
    Mc.ensure(HalC2.StorageCleanup)

    left = cleanup_timer_ms()
    assert left > 55_000 and left <= 60_000
    assert File.exists?(old)

    fire_sweep()
    refute File.exists?(old)
    context
  end

  step "again every hour", context do
    left = cleanup_timer_ms()
    assert left > 3_595_000 and left <= 3_600_000
    old = artifact(context, "older.png", 5)
    fire_sweep()
    refute File.exists?(old)
    assert cleanup_timer_ms() > 3_595_000
    context
  end

  step "the user changes the storage cleanup settings", context do
    World.provider_services()
    World.start_storage_cleanup(context)
    old = artifact(context, "old.png", 4)
    fresh = artifact(context, "fresh.png", 1)
    World.merge_settings(%{"storageCleanup" => %{"browserArtifactsAfterDays" => 3}})
    # The settings change reached the cleaner before this call did.
    _ = :sys.get_state(HalC2.StorageCleanup)
    Map.put(context, :artifacts, %{old: old, fresh: fresh})
  end

  step "the MC sweeps with the new settings", context do
    refute File.exists?(context.artifacts.old)
    assert File.exists?(context.artifacts.fresh)
    context
  end

  step ~r/^worktree cleanup removes worktrees (?<rule>after 7 idle days|once merged|once their thread is deleted|when unchanged from default)$/,
       %{args: [rule]} = context do
    Mc.ensure(HalC2.Settings)
    # The worktree steps shared with settings/storage.feature need a project ("api").
    context =
      if context[:projects] in [nil, %{}], do: World.create_project(context, "api"), else: context

    rules =
      case rule do
        "after 7 idle days" -> %{"worktreeAfterDays" => 7}
        "once merged" -> %{"worktreeOnMerge" => true}
        "once their thread is deleted" -> %{"worktreeOnDelete" => true}
        "when unchanged from default" -> %{"worktreeUnchanged" => true}
      end

    World.merge_settings(%{"storageCleanup" => rules})
    context
  end

  step "the thread keeps its branch and path", context do
    %{thread: title, branch: branch, path: path, root: repo} = context.worktree
    thread = World.thread(context, title)
    assert thread["branch"] == branch
    assert thread["worktreePath"] == path
    assert World.git!(repo, ["rev-parse", "--verify", "--quiet", branch]) != ""
    context
  end

  # With a control worktree, idle as long and nothing else, that the same sweep removes.
  step ~r/^a thread's worktree idle for 8 days (?<reason>.+)$/, %{args: [reason]} = context do
    context = World.worktree_thread(context, "main")
    main = context.worktree
    context = World.worktree_thread(context, "control")
    context = Map.merge(context, %{worktree: main, control: context.worktree.path})

    context =
      case reason do
        "is used by two threads" ->
          fields = %{"branch" => main.branch, "worktreePath" => main.path}

          context
          |> World.create_thread("second", nil, fields)
          |> World.backdate_thread("second", World.days(8))

        "has uncommitted changes" ->
          File.write!(Path.join(main.path, "README.md"), "changed\n")
          context

        "has ignored files other than node_modules" ->
          File.write!(Path.join([main.root, ".git", "info", "exclude"]), ".env\nnode_modules/\n")
          File.write!(Path.join(main.path, ".env"), "SECRET=1\n")
          context

        "has a terminal open in it" ->
          World.provider_services()

          {_, context} =
            World.call!(context, "terminal.open", %{
              "threadId" => World.thread_id(context, "main"),
              "terminalId" => "default",
              "cwd" => main.path
            })

          context

        "has a running provider session" ->
          context = context |> World.fake_codex() |> World.socket_message("main", "hello")
          World.await_run(context, "main", &(&1["status"] == "completed"))
          assert [_] = Registry.lookup(HalC2.Codex.Registry, World.thread_id(context, "main"))
          context

        "belongs to a thread that is running" ->
          World.add_run(context, "main", "running")

        "is another project's root" ->
          World.create_project(context, "nested", %{"workspaceRoot" => main.path})
      end

    context
    |> World.backdate_thread("main", World.days(8))
    |> World.backdate_thread("control", World.days(8))
  end

  step "worktree cleanup is on for the environment", context do
    Mc.ensure(HalC2.Settings)
    World.merge_settings(%{"storageCleanup" => %{"worktreeAfterDays" => 7}})
    context
  end

  step "one project overrides it to off", context do
    context = World.worktree_thread(context, "kept", "api")
    kept = context.worktree
    context = World.worktree_thread(context, "control", "web")
    control = context.worktree.path

    World.merge_settings(%{
      "projectSettingsOverrides" => %{
        World.project(context, "api").id => %{"worktreeCleanup" => %{"mode" => "off"}}
      }
    })

    context
    |> Map.merge(%{worktree: kept, control: control})
    |> World.backdate_thread("kept", World.days(8))
    |> World.backdate_thread("control", World.days(8))
  end

  # One worktree for each, whose root Git calls clean, with a control nothing is wrong
  # with. The rule lets ignored files go, so nothing but what is in the folder keeps it.
  step "an idle managed worktree looks clean at its root but contains a nested git repository, a bare repository layout, or an unreadable subdirectory",
       context do
    Mc.ensure(HalC2.Settings)

    World.merge_settings(%{
      "storageCleanup" => %{
        "worktreeAfterDays" => 7,
        "worktreeKeepWhen" => "uncommitted-changes"
      }
    })

    {found, context} =
      Enum.map_reduce(~w(nested bare unreadable control), context, fn title, context ->
        context = World.worktree_thread(context, title)
        %{path: path, root: root} = context.worktree
        File.write!(Path.join(root, ".git/info/exclude"), "cache/\n")
        folder = Path.join(path, "cache/#{title}")
        File.mkdir_p!(folder)
        File.write!(Path.join(folder, "work.txt"), "mine\n")

        case title do
          # In a folder of tracked files, where Git does not look for one.
          "nested" ->
            File.mkdir_p!(Path.join(path, "lib"))
            File.write!(Path.join(path, "lib/x.txt"), "x\n")
            World.git!(path, ~w(add lib))
            World.git!(path, ~w(commit -q -m lib))
            World.git!(Path.join(path, "lib"), ~w(init -q))

          "bare" ->
            World.git!(folder, ~w(init -q --bare))

          "unreadable" ->
            File.chmod!(folder, 0o000)
            ExUnit.Callbacks.on_exit(fn -> File.chmod(folder, 0o755) end)

          "control" ->
            :ok
        end

        assert World.git!(path, ~w(status --porcelain)) == ""
        {{title, path}, World.backdate_thread(context, title, World.days(8))}
      end)

    Map.put(context, :found, Map.new(found))
  end

  step("storage cleanup scans managed worktrees", context, do: World.sweep_storage(context))

  step "that worktree is retained rather than removed", context do
    {control, found} = Map.pop!(context.found, "control")
    refute File.exists?(control), "the sweep removes a worktree nothing keeps"
    reasons = Map.new(HalC2.StorageCleanup.report(), &{&1["path"], &1["reason"]})

    assert Map.new(found, fn {title, path} -> {title, reasons[Path.expand(path)]} end) == %{
             "nested" => "Has a nested repository (lib/)",
             "bare" => "Has a nested repository (cache/bare/)",
             "unreadable" => "Has a folder that cannot be read (cache/unreadable/)"
           }

    File.chmod!(Path.join(found["unreadable"], "cache/unreadable"), 0o755)

    for {title, path} <- found,
        do: assert(File.read!(Path.join(path, "cache/#{title}/work.txt")) == "mine\n")

    context
  end

  step "that project's worktrees are kept", context do
    assert File.dir?(context.worktree.path)
    refute File.exists?(context.control), "the other project's idle worktree should go"
    context
  end

  # The environment removes a deleted thread's worktree; "api" keeps its own, and
  # "web", which says nothing of its own, is the control the same sweep cleans.
  step "a project overrides automatic worktree cleanup and its worktrees are retained on deletion",
       context do
    Mc.ensure(HalC2.Settings)
    World.merge_settings(%{"storageCleanup" => %{"worktreeOnDelete" => true}})
    context = World.worktree_thread(context, "kept", "api")
    kept = context.worktree.path
    context = World.worktree_thread(context, "control", "web")

    World.merge_settings(%{
      "projectSettingsOverrides" => %{
        World.project(context, "api").id => %{
          "worktreeCleanup" => %{"mode" => "off"},
          "defaultAutoPull" => true
        }
      }
    })

    Map.put(context, :retained, %{path: kept, control: context.worktree.path})
  end

  step "the user deletes the project and the MC restarts", context do
    context =
      Enum.reduce(["api", "web"], context, fn name, context ->
        {_, context} =
          World.call!(context, "projects.mutate", %{
            "type" => "project.delete",
            "projectId" => World.project(context, name).id,
            "force" => true
          })

        context
      end)

    %{context | mc: Mc.restart(context.mc), clients: %{}}
  end

  step "cleanup still follows the project's override for those worktrees", context do
    context = World.sweep_storage(context)
    refute File.exists?(context.retained.control), "the sweep removes what nothing keeps"
    assert File.dir?(context.retained.path)
    context
  end

  # A `git` first on PATH pauses the sweep at its first look at the worktree's
  # ignored files until the test lets it go (over a local TCP port).
  step "a worktree qualified for removal when the sweep began", context do
    Mc.ensure(HalC2.Settings)
    World.merge_settings(%{"storageCleanup" => %{"worktreeAfterDays" => 7}})
    context = World.worktree_thread(context, "main")
    main = context.worktree
    context = World.worktree_thread(context, "control")

    context =
      context
      |> Map.merge(%{worktree: main, control: context.worktree.path})
      |> World.backdate_thread("main", World.days(8))
      |> World.backdate_thread("control", World.days(8))

    {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false, packet: :line, reuseaddr: true])
    {:ok, port} = :inet.port(listen)
    bin = Mc.tmp_dir(context.mc, "git-bin")
    git = System.find_executable("git")
    {real_path, 0} = System.cmd("realpath", [main.path])

    File.write!(Path.join(bin, "git"), """
    #!/bin/bash
    if [[ " $* " == *" ls-files "* ]] && [[ " $* " == *" --ignored "* ]] && [ "$(pwd -P)" = #{sh(String.trim(real_path))} ] && mkdir #{sh(bin)}/paused 2>/dev/null; then
      exec 3<>/dev/tcp/127.0.0.1/#{sh(port)}
      echo paused >&3
      read -r _ <&3
      exec 3>&-
    fi
    exec #{sh(git)} "$@"
    """)

    File.chmod!(Path.join(bin, "git"), 0o755)
    World.put_os_env("PATH", bin <> ":" <> System.get_env("PATH", ""))
    World.provider_services()
    World.start_storage_cleanup(context)
    Map.put(context, :pause, listen)
  end

  step "a terminal opened in it during the sweep", context do
    sweep = Task.async(fn -> HalC2.StorageCleanup.sweep() end)
    {:ok, git} = :gen_tcp.accept(context.pause, 10_000)
    assert {:ok, "paused\n"} = :gen_tcp.recv(git, 0, 10_000)

    {_, context} =
      World.call!(context, "terminal.open", %{
        "threadId" => World.thread_id(context, "main"),
        "terminalId" => "default",
        "cwd" => context.worktree.path
      })

    :ok = :gen_tcp.send(git, "go\n")
    assert :ok = Task.await(sweep, 30_000)
    context
  end

  step "the sweep removed a thread's worktree", context do
    context = World.fake_codex(context)
    World.merge_settings(%{"storageCleanup" => %{"worktreeUnchanged" => true}})
    # Unchanged is measured against origin's default branch.
    context =
      context
      |> World.create_project("api")
      |> World.github_origin()
      |> World.worktree_thread("main")
      # The unchanged rule waits for the thread to have settled, and not moments ago
      # (upstream #35941).
      |> World.patch_thread("main", %{
        "createdAt" => World.iso_from_now(-World.days(1)),
        "settledAt" => World.iso_from_now(-World.days(1) + 60 * 60 * 1_000)
      })

    World.provider_services()
    World.start_storage_cleanup(context)
    :ok = HalC2.StorageCleanup.sweep()
    refute File.exists?(context.worktree.path)
    context
  end

  step "the user continues the thread", context do
    context = World.socket_message(context, "main", "carry on")
    World.await_run(context, "main", &(&1["status"] == "completed"))
    context
  end

  step "the worktree can be recreated from the thread's branch", context do
    %{path: path, branch: branch} = context.worktree
    assert File.dir?(path)
    assert World.git!(path, ~w(rev-parse --abbrev-ref HEAD)) == branch
    assert World.thread(context, "main")["worktreePath"] == path
    context
  end

  step "browser artifacts are kept for 3 days", context do
    World.provider_services()
    World.start_storage_cleanup(context)
    World.merge_settings(%{"storageCleanup" => %{"browserArtifactsAfterDays" => 3}})

    Map.put(context, :artifacts, %{
      old: artifact(context, "old.png", 4),
      fresh: artifact(context, "fresh.png", 2)
    })
  end

  step "artifacts older than 3 days are removed", context do
    refute File.exists?(context.artifacts.old)
    context
  end

  step "newer ones stay", context do
    assert File.exists?(context.artifacts.fresh)
    context
  end
end
