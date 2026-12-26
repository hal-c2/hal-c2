defmodule HalC2.BackgroundPolicy do
  @moduledoc """
  When an MC may do background work nobody is looking at.

  Clients report what they show and whether they are in front
  (`server.reportClientActivity`): each report is a lease on some scopes (a
  checkout's VCS status, a provider's status, a thread) that expires unless
  renewed, and goes with its socket. The desktop reports its host's power
  (`server.reportHostPowerState`). Periodic work asks `run_scope_work?/1`: a
  foreground client (any client, in the "performance" profile) must want the scope,
  and neither that client nor the host may be constrained by the background
  activity settings (locked, low power, on battery, hot).

  Watchers (`subscribe/1`, `subscribeBackgroundPolicy`) get
  `{:hal_c2_background_policy, mc, snapshot}` whenever the policy changes. Until a
  desktop reports host power, a Linux MC reads whether it is on battery from
  `/sys/class/power_supply` every 30 seconds.
  """

  use GenServer

  @default_ttl 45_000
  @power_every 30_000
  @max_ttl 120_000
  @max_leases_per_client 16
  @presets %{
    "performance" => %{
      "automaticGitFetchInterval" => 15_000,
      "providerHealthRefreshInterval" => 60_000,
      "pauseWhenHostLocked" => true,
      "pauseWhenHostLowPower" => false,
      "pauseWhenClientLowPower" => false,
      "pauseWhenOnBattery" => false
    },
    "balanced" => %{
      "automaticGitFetchInterval" => 30_000,
      "providerHealthRefreshInterval" => 300_000,
      "pauseWhenHostLocked" => true,
      "pauseWhenHostLowPower" => true,
      "pauseWhenClientLowPower" => true,
      "pauseWhenOnBattery" => false
    },
    "battery-saver" => %{
      "automaticGitFetchInterval" => 0,
      "providerHealthRefreshInterval" => 900_000,
      "pauseWhenHostLocked" => true,
      "pauseWhenHostLowPower" => true,
      "pauseWhenClientLowPower" => true,
      "pauseWhenOnBattery" => true
    }
  }

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc """
  The background activity settings in effect: a profile's preset with any custom
  overrides, durations in milliseconds, plus `"profile"`.
  """
  def settings(server_settings \\ HalC2.Settings.settings()) do
    activity = server_settings["backgroundActivity"] || %{}

    profile =
      case activity["profile"] do
        "custom" -> activity["baseProfile"] || "balanced"
        profile when is_map_key(@presets, profile) -> profile
        _ -> "balanced"
      end

    overrides = if activity["profile"] == "custom", do: activity["overrides"] || %{}, else: %{}

    @presets[profile]
    |> Map.merge(Map.take(overrides, Map.keys(@presets[profile])))
    |> Map.put("profile", profile)
  end

  @doc "Records a client's activity report for its socket (`pid`) and session."
  def report_client_activity(session, pid, input),
    do: GenServer.cast(__MODULE__, {:lease, session, pid, input})

  def report_host_power(snapshot), do: GenServer.cast(__MODULE__, {:power, snapshot})

  @doc """
  The host power held and how many milliseconds ago, by the MC's clock, the MC received it:
  `nil` for the MC's own reading. The report's `updatedAt` is the client's clock, which may be
  minutes off, so staleness is judged from this age.
  """
  def host_power do
    GenServer.call(__MODULE__, :host_power)
  catch
    :exit, {:noproc, _} -> {unknown_power(), nil}
  end

  @doc "Sends `pid` the policy whenever it changes; returns the current one."
  def subscribe(pid, ref \\ nil), do: GenServer.call(__MODULE__, {:subscribe, pid, ref})
  def unsubscribe(pid, ref \\ nil), do: GenServer.cast(__MODULE__, {:unsubscribe, pid, ref})

  @doc "`server.getBackgroundPolicy`: `BackgroundPolicySnapshot`."
  def snapshot do
    GenServer.call(__MODULE__, :snapshot)
  catch
    :exit, {:noproc, _} -> compute(%{}, unknown_power(), settings(), now_ms())
  end

  @doc """
  Whether periodic work for `scope` (`%{"type" => "vcs-status", "cwd" => cwd}` and
  so on) should run now.
  """
  def run_scope_work?(scope) do
    GenServer.call(__MODULE__, {:scope, scope})
  catch
    # An MC without the policy (tools, tests) does its work.
    :exit, {:noproc, _} -> true
    # An MC too slow to answer skips this round.
    :exit, {:timeout, _} -> false
  end

  @doc """
  Whether periodic work that is for no one scope should run now: a client is in the
  foreground, and neither it nor the host is constrained.
  """
  def run_work? do
    GenServer.call(__MODULE__, :snapshot)["shouldRunOpportunisticWork"]
  catch
    # As `run_scope_work?/1`.
    :exit, {:noproc, _} -> true
    :exit, {:timeout, _} -> false
  end

  @doc """
  Whether a client has thread `thread_id` in the foreground: visible, focused or
  just used, and reporting the thread's scope. The MC notifies about a thread
  nobody is watching (`HalC2.Plugins.turn_finished/2`).
  """
  def watched?(thread_id) do
    GenServer.call(__MODULE__, {:watched, %{"type" => "thread", "threadId" => thread_id}})
  catch
    :exit, {:noproc, _} -> false
    :exit, {:timeout, _} -> false
  end

  # --- server ------------------------------------------------------------------------

  @impl true
  def init(nil) do
    send(self(), :probe_power)

    {:ok,
     %{
       leases: %{},
       power: unknown_power(),
       power_received: nil,
       monitors: %{},
       watchers: %{},
       power_timer: nil
     }}
  end

  @impl true
  def handle_call(:snapshot, _from, state),
    do: {:reply, compute(state.leases, state.power, settings(), now_ms()), state}

  def handle_call(:host_power, _from, state) do
    age = if state.power_received, do: System.monotonic_time(:millisecond) - state.power_received
    {:reply, {state.power, age}, state}
  end

  def handle_call({:subscribe, pid, ref}, _from, state) do
    watchers = HalC2.Watchers.add(state.watchers, pid, ref)
    {:reply, {:ok, current(state)}, %{state | watchers: watchers}}
  end

  def handle_call({:watched, scope}, _from, state) do
    now = now_ms()

    {:reply,
     Enum.any?(Map.values(state.leases), &(foreground?(&1, now) and has_scope?(&1, scope))),
     state}
  end

  def handle_call({:scope, scope}, _from, state) do
    settings = settings()
    now = now_ms()

    allowed =
      not host_constrained?(state.power, settings) and
        Enum.any?(Map.values(state.leases), fn lease ->
          active?(lease, now) and has_scope?(lease, scope) and
            not client_constrained?(lease, settings) and
            (settings["profile"] == "performance" or foreground?(lease, now))
        end)

    {:reply, allowed, state}
  end

  @impl true
  def handle_cast({:lease, session, pid, input}, state) do
    now = now_ms()
    ttl = input["ttlMs"] |> then(&if(is_number(&1), do: &1, else: @default_ttl))
    ttl = ttl |> max(1_000) |> min(@max_ttl) |> round()
    rpc_client = inspect(pid)

    lease =
      input
      |> Map.take(
        ~w(clientId clientKind visible focused recentlyInteracted appState lowPowerMode batteryState networkType scopes)
      )
      |> Map.merge(%{
        "sessionId" => session || "anonymous",
        "rpcClientId" => rpc_client,
        "updatedAt" => iso(now),
        "expiresAt" => iso(now + ttl),
        :expires_ms => now + ttl,
        :updated_ms => now,
        :pid => pid
      })

    key = {pid, input["clientId"]}
    came_back(state.leases[key], lease, now)

    leases =
      state.leases
      |> Map.reject(fn {_key, lease} -> not active?(lease, now) end)
      |> cap(pid, key)
      |> Map.put(key, lease)

    monitors =
      Map.put_new_lazy(state.monitors, pid, fn -> Process.monitor(pid) end)

    Process.send_after(self(), {:expire, key, lease.expires_ms}, ttl)
    {:noreply, notify(state, %{state | leases: leases, monitors: monitors})}
  end

  def handle_cast({:unsubscribe, pid, ref}, state) do
    watchers = HalC2.Watchers.remove(state.watchers, pid, ref)
    {:noreply, %{state | watchers: watchers}}
  end

  def handle_cast({:power, snapshot}, state) do
    # A report replaces the MC's own reading whatever its stamp, since the client's
    # clock may lag the MC's. Between two reports, which share the client's clock, an
    # older one (reordered on the way) is dropped.
    newer =
      with false <- state.power["source"] in ["unknown", "node-linux"],
           {:ok, at, _} <- DateTime.from_iso8601(snapshot["updatedAt"] || ""),
           {:ok, held, _} <- DateTime.from_iso8601(state.power["updatedAt"] || "") do
        DateTime.compare(at, held) != :lt
      else
        _ -> true
      end

    # Kept beside the report, stamped by the MC's clock when it arrives.
    received = System.monotonic_time(:millisecond)

    {:noreply,
     if(newer,
       do: notify(state, %{state | power: snapshot, power_received: received}),
       else: state
     )}
  end

  # A lease not renewed by the time it expires goes.
  @impl true
  def handle_info({:expire, key, expires_ms}, state) do
    case state.leases do
      %{^key => %{expires_ms: ^expires_ms}} ->
        {:noreply, notify(state, %{state | leases: Map.delete(state.leases, key)})}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({:DOWN, _ref, :process, pid, _}, state) do
    leases = Map.reject(state.leases, fn {{owner, _}, _} -> owner == pid end)

    next = %{
      state
      | leases: leases,
        monitors: Map.delete(state.monitors, pid),
        watchers: Map.delete(state.watchers, pid)
    }

    {:noreply, notify(state, next)}
  end

  # A desktop's report wins; without one the MC asks the operating system.
  def handle_info(:probe_power, state) do
    if state.power_timer, do: Process.cancel_timer(state.power_timer)
    state = %{state | power_timer: Process.send_after(self(), :probe_power, @power_every)}

    case state.power["source"] in ["unknown", "node-linux"] && os_power() do
      # The MC's own reading has no receive age (`host_power/0`).
      %{} = power -> {:noreply, notify(state, %{state | power: power, power_received: nil})}
      _ -> {:noreply, state}
    end
  end

  defp current(state), do: compute(state.leases, state.power, settings(), now_ms())

  # Tells watchers when the policy changed, not when only its time did.
  defp notify(before, next) do
    if next.watchers != %{} do
      snapshot = current(next)

      drop =
        &(&1
          |> Map.delete("updatedAt")
          |> Map.update!("hostPower", fn p -> Map.delete(p, "updatedAt") end))

      if drop.(snapshot) != drop.(current(before)),
        do: HalC2.Watchers.notify(next.watchers, {:hal_c2_background_policy, node(), snapshot})
    end

    next
  end

  # Whether a Linux host runs on battery, from its power supplies: any mains or USB
  # supply online means plugged in; a battery with none online means on battery.
  defp os_power do
    with dir when is_binary(dir) <-
           Application.get_env(:hal_c2, :power_supply_dir, "/sys/class/power_supply"),
         {:unix, :linux} <- Application.get_env(:hal_c2, :os_type, :os.type()),
         {:ok, names} <- File.ls(dir) do
      supplies =
        for name <- names do
          read = &(Path.join([dir, name, &1]) |> File.read() |> then(fn r -> elem(r, 1) end))
          {String.trim(to_string(read.("type"))), String.trim(to_string(read.("online")))}
        end

      external = for {type, online} <- supplies, type in ["Mains", "USB"], do: online
      battery? = Enum.any?(supplies, &(elem(&1, 0) == "Battery"))

      on_battery =
        cond do
          "1" in external -> "false"
          battery? -> "true"
          true -> nil
        end

      if on_battery,
        do: %{
          unknown_power()
          | "source" => "node-linux",
            "onBattery" => on_battery,
            "stale" => false
        }
    else
      _ -> nil
    end
  end

  # A client come back to its window (upstream #13253) has the local status of the
  # checkouts it shows read again; the remote is only fetched on the fetch interval,
  # so a zero interval neither fetches nor pulls.
  defp came_back(previous, lease, now) do
    if foreground?(lease, now) and not (is_map(previous) and foreground?(previous, now)) do
      for %{"type" => "vcs-status", "cwd" => cwd} when is_binary(cwd) <-
            List.wrap(lease["scopes"]),
          do: HalC2.Vcs.Watch.came_back(cwd)
    end

    :ok
  end

  # A client connection keeps at most 16 leases; the oldest goes first.
  defp cap(leases, pid, key) do
    own = for {{owner, _} = k, lease} <- leases, owner == pid, k != key, do: {k, lease}

    if length(own) >= @max_leases_per_client do
      {oldest, _} = Enum.min_by(own, fn {_k, lease} -> lease.updated_ms end)
      Map.delete(leases, oldest)
    else
      leases
    end
  end

  # --- rules ---------------------------------------------------------------------------

  defp active?(lease, now), do: lease.expires_ms > now

  defp foreground?(lease, now),
    do:
      active?(lease, now) and lease["visible"] == true and
        (lease["focused"] == true or lease["recentlyInteracted"] == true)

  defp has_scope?(lease, scope),
    do: Enum.any?(lease["scopes"] || [], &(scope_key(&1) == scope_key(scope)))

  defp scope_key(%{"type" => type} = scope) when type in ["vcs-status", "git-refs"],
    do: "#{type}:#{scope["cwd"]}"

  defp scope_key(%{"type" => "thread", "threadId" => id}), do: "thread:#{id}"

  defp scope_key(%{"type" => "provider-status"} = scope),
    do:
      if(scope["instanceId"],
        do: "provider-status:#{scope["instanceId"]}",
        else: "provider-status"
      )

  defp scope_key(%{"type" => type}), do: type

  defp host_constrained?(power, settings) do
    cond do
      power["stale"] == true -> false
      power["suspended"] == true -> true
      settings["pauseWhenHostLocked"] and power["locked"] == "true" -> true
      power["thermalState"] in ["serious", "critical"] -> true
      settings["pauseWhenHostLowPower"] and power["lowPowerMode"] == "true" -> true
      true -> settings["pauseWhenOnBattery"] and power["onBattery"] == "true"
    end
  end

  defp client_constrained?(lease, settings) do
    (settings["pauseWhenClientLowPower"] and lease["lowPowerMode"] == "true") or
      (settings["pauseWhenOnBattery"] and lease["batteryState"] == "unplugged")
  end

  defp compute(leases, power, settings, now) do
    active = for {_key, lease} <- leases, active?(lease, now), do: lease
    foreground = Enum.filter(active, &foreground?(&1, now))

    %{
      "hostPower" => power,
      "leases" => Enum.map(active, &Map.drop(&1, [:expires_ms, :updated_ms, :pid])),
      "activeForegroundLeaseCount" => length(foreground),
      "activeScopeKeys" =>
        active
        |> Enum.flat_map(&(&1["scopes"] || []))
        |> Enum.map(&scope_key/1)
        |> Enum.uniq()
        |> Enum.sort(),
      "shouldRunOpportunisticWork" =>
        Enum.any?(foreground, &(not client_constrained?(&1, settings))) and
          not host_constrained?(power, settings),
      "updatedAt" => iso(now)
    }
  end

  defp unknown_power do
    %{
      "source" => "unknown",
      "idle" => "unknown",
      "idleSeconds" => nil,
      "locked" => "unknown",
      "suspended" => false,
      "onBattery" => "unknown",
      "lowPowerMode" => "unknown",
      "thermalState" => "unknown",
      "stale" => true,
      "updatedAt" => iso(now_ms())
    }
  end

  defp now_ms, do: System.system_time(:millisecond)
  defp iso(ms), do: ms |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()
end
