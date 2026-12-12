defmodule HalC2.ModelRefresh do
  @moduledoc """
  Reads the providers' model lists again while the MC runs. Boot reads each list
  once, so without this a model a provider ships later, or a list a slow or failed
  boot check missed, only shows after a restart or a refresh by hand.

  Every `:model_refresh_ms` (15 minutes) Codex's and Claude's lists are read again
  and every ACP agent gets the status read it gets at boot (`HalC2.Acp.load/1`,
  which launches no Antigravity runtime). Each keeps what it had when a read
  fails, so a refresh never loses a model. Codex and Claude tell clients only of
  a change; each ACP read tells them as boot's does. A Codex check or ACP read
  that failed is retried sooner, a minute after, then backing off to the
  interval; an agent waiting on a sign-in is not, as that waits on the user.
  `config :hal_c2, model_refresh_ms: false` turns it off.

  The reads run in an unlinked task, so this process stays free for an upgrade to
  suspend, and a read that crashes is retried rather than taking it down. Each
  tick's receipt is the telemetry event `[:hal_c2, :model_refresh, :read]`, with
  `%{action: :full | :retry, acp: ACP ids asked to read again, failing: boolean}`
  (`HalC2.Acp.load/1` skips disabled ones).
  """

  use GenServer
  require Logger

  @interval_ms :timer.minutes(15)
  @retry_ms :timer.minutes(1)

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  # Options (for tests): `:interval` and `:retry` in place of the app env's
  # `:model_refresh_ms` and `:model_refresh_retry_ms`, and `:read`, the function
  # each tick's reads run (`run/1`).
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
        read = Keyword.get(opts, :read, &run/1)
        {:ok, Map.merge(state, %{task: nil, tasks: tasks, read: read})}

      _off ->
        :ignore
    end
  end

  @impl true
  def handle_info(:tick, %{task: nil} = state) do
    now = System.monotonic_time(:millisecond)
    action = if now >= state.full_at, do: :full, else: :retry
    task = Task.Supervisor.async_nolink(state.tasks, fn -> state.read.(action) end)
    {:noreply, %{state | task: {task.ref, action}}}
  end

  def handle_info({ref, read}, %{task: {ref, action}} = state) do
    Process.demonitor(ref, [:flush])
    done(state, action, read)
  end

  # A read that crashed counts as failing: it is retried on the short clock.
  def handle_info({:DOWN, ref, :process, _pid, reason}, %{task: {ref, action}} = state) do
    Logger.warning("refreshing provider models failed: #{inspect(reason)}")
    done(state, action, %{acp: [], failing: true})
  end

  def handle_info(_other, state), do: {:noreply, state}

  defp done(state, action, read) do
    :telemetry.execute([:hal_c2, :model_refresh, :read], %{}, Map.put(read, :action, action))
    {delay, next} = schedule(state, System.monotonic_time(:millisecond), action, read.failing)
    Process.send_after(self(), :tick, delay)
    {:noreply, %{next | task: nil}}
  end

  @doc """
  When the next tick comes after a `:full` or `:retry` tick at `now`, and the state
  it finds: a full read every `interval`, and while a check is `failing?` a retry
  after `backoff`, which doubles up to the interval and starts over once nothing
  fails. Never later than the next full read, never sooner than `retry`.
  """
  @spec schedule(map, integer, :full | :retry, boolean) :: {pos_integer, map}
  def schedule(state, now, action, failing?) do
    full_at = if action == :full, do: now + state.interval, else: state.full_at
    until_full = max(full_at - now, 1)

    if failing? do
      {min(state.backoff, until_full),
       %{state | full_at: full_at, backoff: min(state.backoff * 2, state.interval)}}
    else
      {until_full, %{state | full_at: full_at, backoff: state.retry}}
    end
  end

  # The ACP agents this tick read again, and whether a check still fails once
  # its reads are done.
  defp run(:full) do
    codex_load()
    HalC2.Claude.Provider.load()
    ids = HalC2.Acp.instances()
    HalC2.Acp.load(ids)
    %{acp: ids, failing: failing?()}
  end

  defp run(:retry) do
    if codex_failing?(), do: codex_load()
    ids = acp_failing()
    if ids != [], do: HalC2.Acp.load(ids)
    %{acp: ids, failing: failing?()}
  end

  # Codex's check tells no one itself (a refresh tells clients once all are read).
  defp codex_load do
    before = HalC2.Codex.Provider.checked()
    HalC2.Codex.Provider.load()
    if HalC2.Codex.Provider.checked() != before, do: HalC2.Settings.notify_providers()
  end

  defp failing?, do: codex_failing?() or acp_failing() != []

  # An installed, enabled Codex whose check failed or never got its model list.
  defp codex_failing? do
    Enum.any?(HalC2.Codex.Provider.entries(), fn entry ->
      id = entry["instanceId"]

      entry["enabled"] == true and entry["installed"] == true and
        (HalC2.Codex.Provider.check_state(id) != :ok or
           HalC2.Codex.Provider.listed_models(id) == nil)
    end)
  end

  defp acp_failing,
    do: Enum.filter(HalC2.Acp.instances(), &(HalC2.Acp.enabled?(&1) and HalC2.Acp.failed?(&1)))
end
