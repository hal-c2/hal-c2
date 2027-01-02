defmodule HalC2.ModelRefresh do
  @moduledoc """
  Reads the providers' model lists again while the MC runs. Boot reads each list
  once, so without this a model a provider ships later, or a list a slow or failed
  boot check missed, only shows after a restart or a refresh by hand.

  Every `:model_refresh_ms` (15 minutes) Codex's and Claude's lists are read again
  and every ACP agent gets the status read it gets at boot (`HalC2.Acp.load/1`,
  which launches no Antigravity runtime), but for a registry agent that answered since
  the tick before (`HalC2.Acp.periodic_check/2`). Each keeps what it had when a read
  fails, so a refresh never loses a model. Codex and Claude tell clients only of
  a change; each ACP read tells them as boot's does. A Codex check or ACP read
  that failed is retried sooner, a minute after, then backing off to the
  interval; an agent waiting on a sign-in is not, as that waits on the user.
  `config :hal_c2, model_refresh_ms: false` turns it off.

  One failed check does not make a ready provider unavailable: the failure is held
  back, the provider stays ready, and it alone is checked again 30 seconds later
  (`:recheck`). That check's failure is shown, unless a refresh by hand found the
  provider ready in between: then it is a first one again. A signed-out answer is never held back,
  and neither is anything a refresh by hand or the boot check finds.

  Applying settings, whichever they are, checks each enabled provider that is shown
  signed out again, as a refresh of it by hand does: nothing watches a CLI's own login,
  so the user may have signed in outside HAL-C2. So is each Codex instance the change
  makes run otherwise than when it was last checked (`HalC2.Codex.Provider.outdated/0`);
  Claude's and the ACP agents' are read anew as they are listed. One such check runs at
  a time, and settings applied meanwhile are followed by one more. Its receipt is the
  telemetry event `[:hal_c2, :model_refresh, :sign_ins]` with `%{again: boolean}`,
  whether one follows.

  Every minute it also asks for the model manifest, which mostly is not due
  (`HalC2.ModelManifest.keep/1`).

  The reads run in an unlinked task, so this process stays free for an upgrade to
  suspend, and a read that crashes is retried rather than taking it down. Each
  tick's receipt is the telemetry event `[:hal_c2, :model_refresh, :read]`, with
  `%{action: :full | :retry | :recheck, acp: ACP ids asked to read again,
  failing: boolean, held: instances whose failure was held back}` (disabled ones are
  skipped) and the measurement `next_ms`, when the next tick comes.
  """

  use GenServer
  require Logger

  @interval_ms :timer.minutes(15)
  @retry_ms :timer.minutes(1)
  @recheck_ms :timer.seconds(30)
  @manifest_ms :timer.minutes(1)

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  # Options (for tests): `:interval` and `:retry` in place of the app env's
  # `:model_refresh_ms` and `:model_refresh_retry_ms`, `:read`, the function each
  # tick's reads run (`run/2`), `:sign_ins`, the one applied settings run, and
  # `:manifest`, the one that keeps the model manifest.
  @impl true
  def init(opts) do
    case Keyword.get_lazy(opts, :interval, fn ->
           Application.get_env(:hal_c2, :model_refresh_ms, @interval_ms)
         end) do
      interval when is_integer(interval) and interval > 0 ->
        retry =
          opts
          |> Keyword.get_lazy(:retry, fn ->
            Application.get_env(:hal_c2, :model_refresh_retry_ms, @retry_ms)
          end)
          |> min(interval)

        now = System.monotonic_time(:millisecond)
        # Boot reads the lists itself; the first tick only retries what it failed.
        state = %{interval: interval, retry: retry, full_at: now + interval, backoff: retry}
        Process.send_after(self(), :tick, retry)
        # Linked, so its reads end with this process.
        {:ok, tasks} = Task.Supervisor.start_link()
        # No read or check is the real one (the tick, `check_sign_ins/1`): a stored
        # anonymous fun would point into the code a hot load purges.
        read = Keyword.get(opts, :read)
        :ok = HalC2.Settings.watch(self())
        sign_ins = %{check: Keyword.get(opts, :sign_ins), task: nil}

        manifest = Keyword.get(opts, :manifest, &HalC2.Environment.keep_manifest/0)
        # Boot asks for it itself.
        Process.send_after(self(), :manifest, @manifest_ms)

        {:ok,
         Map.merge(state, %{
           task: nil,
           tasks: tasks,
           read: read,
           held: [],
           sign_ins: sign_ins,
           manifest: manifest
         })}

      _off ->
        :ignore
    end
  end

  @impl true
  def handle_info(:tick, %{task: nil} = state) do
    now = System.monotonic_time(:millisecond)

    action =
      cond do
        now >= state.full_at -> :full
        state.held != [] -> :recheck
        true -> :retry
      end

    %{held: held} = state
    read = state.read || (&run/2)
    task = Task.Supervisor.async_nolink(state.tasks, fn -> read.(action, held) end)
    {:noreply, %{state | task: {task.ref, action}}}
  end

  def handle_info({ref, read}, %{task: {ref, action}} = state) do
    Process.demonitor(ref, [:flush])
    done(state, action, read)
  end

  # A read that crashed counts as failing: it is retried on the short clock.
  def handle_info({:DOWN, ref, :process, _pid, reason}, %{task: {ref, action}} = state) do
    Logger.warning("refreshing provider models failed: #{inspect(reason)}")
    done(state, action, %{acp: [], failing: true, held: []})
  end

  # `sign_ins.task` is the check that runs, and whether settings were applied since.
  def handle_info({:hal_c2_settings, _mc, _settings}, %{sign_ins: sign_ins} = state) do
    case sign_ins.task do
      nil -> {:noreply, check_sign_ins(state)}
      {ref, _again} -> {:noreply, put_in(state.sign_ins.task, {ref, true})}
    end
  end

  def handle_info({ref, _done}, %{sign_ins: %{task: {ref, again}}} = state) do
    Process.demonitor(ref, [:flush])
    {:noreply, sign_ins_checked(state, again)}
  end

  def handle_info({:DOWN, ref, :process, _, reason}, %{sign_ins: %{task: {ref, again}}} = state) do
    Logger.warning("checking signed-out providers failed: #{inspect(reason)}")
    {:noreply, sign_ins_checked(state, again)}
  end

  def handle_info(:manifest, state) do
    Process.send_after(self(), :manifest, @manifest_ms)
    {:ok, _} = Task.Supervisor.start_child(state.tasks, state.manifest)
    {:noreply, state}
  end

  # Settings may be suspended for the same upgrade, so it is asked only now.
  def handle_info(:watch_settings, state) do
    :ok = HalC2.Settings.watch(self())
    {:noreply, state}
  end

  def handle_info(_other, state), do: {:noreply, state}

  @impl true
  def code_change(_old, state, _extra) do
    # A state from before the read and check had defaults holds anonymous funs of
    # the code this load purges; calling one would crash the server.
    state =
      if is_map_key(state, :read),
        do: Map.put(state, :read, HalC2.Upgrade.kept_fun(state.read)),
        else: state

    state =
      if is_map(state[:sign_ins]) and is_map_key(state.sign_ins, :check),
        do: put_in(state.sign_ins.check, HalC2.Upgrade.kept_fun(state.sign_ins.check)),
        else: state

    {:ok, state |> watching() |> keeping()}
  end

  # A process from before failures were held back and settings watched. A read it has
  # running answers in the old shape, so it is let go and the next tick reads again.
  defp watching(state) when is_map_key(state, :sign_ins), do: state

  defp watching(state) do
    send(self(), :watch_settings)
    if state.task, do: Process.send_after(self(), :tick, state.retry)
    sign_ins = %{check: nil, task: nil}
    Map.merge(state, %{task: nil, read: nil, held: [], sign_ins: sign_ins})
  end

  # A process from before it kept the model manifest.
  defp keeping(state) when is_map_key(state, :manifest), do: state

  defp keeping(state) do
    send(self(), :manifest)
    Map.put(state, :manifest, &HalC2.Environment.keep_manifest/0)
  end

  defp check_sign_ins(%{sign_ins: %{check: check}} = state) do
    task = Task.Supervisor.async_nolink(state.tasks, check || (&check_applied/0))
    put_in(state.sign_ins.task, {task.ref, false})
  end

  defp sign_ins_checked(state, again) do
    :telemetry.execute([:hal_c2, :model_refresh, :sign_ins], %{}, %{again: again})
    if again, do: check_sign_ins(state), else: put_in(state.sign_ins.task, nil)
  end

  defp check_applied do
    outdated = HalC2.Codex.Provider.outdated()

    if outdated != [] do
      HalC2.Codex.Provider.load(outdated)
      HalC2.Settings.notify_providers()
    end

    for %{"enabled" => true, "auth" => %{"status" => "unauthenticated"}, "instanceId" => id} <-
          HalC2.Environment.providers(),
        do: HalC2.Environment.refresh_providers(%{"instanceId" => id})
  end

  defp done(state, action, read) do
    outcome = if read.held != [], do: :held, else: read.failing
    {delay, next} = schedule(state, System.monotonic_time(:millisecond), action, outcome)
    Process.send_after(self(), :tick, delay)

    :telemetry.execute(
      [:hal_c2, :model_refresh, :read],
      %{next_ms: delay},
      Map.put(read, :action, action)
    )

    {:noreply, %{next | task: nil, held: read.held}}
  end

  @doc """
  When the next tick comes after a tick at `now`, and the state it finds: a full read
  every `interval`, and while a check is `failing` a retry after `backoff`, which
  doubles up to the interval and starts over once nothing fails. A failure that was
  `:held` back is checked again after 30 seconds, whatever the backoff, which it leaves
  as it was. Never later than the next full read.
  """
  @spec schedule(map, integer, :full | :retry | :recheck, boolean | :held) ::
          {pos_integer, map}
  def schedule(state, now, action, failing) do
    full_at = if action == :full, do: now + state.interval, else: state.full_at
    until_full = max(full_at - now, 1)

    case failing do
      :held ->
        {min(@recheck_ms, until_full), %{state | full_at: full_at}}

      true ->
        {min(state.backoff, until_full),
         %{state | full_at: full_at, backoff: min(state.backoff * 2, state.interval)}}

      false ->
        {until_full, %{state | full_at: full_at, backoff: state.retry}}
    end
  end

  @doc """
  Reads every enabled provider again now, as a full tick does, apart from the ticks. A
  failure it holds back is shown by the next full tick, should it fail again.
  """
  @spec read_all() :: :ok
  def read_all do
    run(:full, [])
    :ok
  end

  # What this tick read again and found: the ACP agents asked, the instances whose
  # failure it held back, and whether a check still fails. `held` are those the last
  # tick held back, the ones a `:recheck` reads. Claude's version check runs once per
  # executable, so only its model list is read here, which a failed read keeps.
  defp run(action, held) do
    codex_ids = ["codex" | HalC2.Settings.instances_of("codex")]
    codex = codex_check(due(action, held, codex_ids, &codex_failing?/1))
    if action == :full, do: HalC2.Claude.Provider.load(claude_on())
    acp_ids = Enum.filter(HalC2.Acp.instances(), &HalC2.Acp.enabled?/1)
    agents = due(action, held, acp_ids, &acp_failing?/1)
    acp = HalC2.Acp.periodic_check(agents, reuse: true)

    failing? =
      Enum.any?(codex_ids, &codex_failing?/1) or
        Enum.any?(HalC2.Acp.instances(), &acp_failing?/1)

    %{acp: agents, held: codex ++ acp, failing: failing?}
  end

  # A Claude that is off here and in every project is not started for its models.
  defp claude_on do
    for id <- HalC2.Claude.Provider.instances(),
        HalC2.Settings.instance_enabled?(id, "claudeAgent") or
          HalC2.Settings.provider_on_in_a_project?(id),
        do: id
  end

  defp due(:full, _held, ids, _failing?), do: ids
  defp due(:recheck, held, ids, _failing?), do: Enum.filter(ids, &(&1 in held))
  defp due(:retry, _held, ids, failing?), do: Enum.filter(ids, failing?)

  # Codex's check tells no one itself (a refresh tells clients once all are read).
  defp codex_check(ids) do
    before = HalC2.Codex.Provider.checked()
    held = HalC2.Codex.Provider.periodic_check(ids)
    if HalC2.Codex.Provider.checked() != before, do: HalC2.Settings.notify_providers()
    held
  end

  # An installed, enabled Codex whose check failed or never got its model list.
  defp codex_failing?(id) do
    entry = HalC2.Codex.Provider.entry(id)

    entry["enabled"] == true and entry["installed"] == true and
      (HalC2.Codex.Provider.check_state(id) != :ok or
         HalC2.Codex.Provider.listed_models(id) == nil)
  end

  defp acp_failing?(id), do: HalC2.Acp.enabled?(id) and HalC2.Acp.failed?(id)
end
