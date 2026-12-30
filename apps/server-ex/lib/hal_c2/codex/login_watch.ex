defmodule HalC2.Codex.LoginWatch do
  @moduledoc """
  Checks a Codex instance again when its login changes outside HAL-C2: `codex login`
  or `codex logout` in a terminal rewrites the `auth.json` in the instance's home
  (`HalC2.Codex.Home.auth_file/1`), and without this its sign-in status, limits and
  models stay as they were until the next check on a clock or by hand.

  Every `:codex_login_check_ms` (3 seconds; false turns it off) each enabled instance's
  file is looked at, never read, and the instances whose file changed are checked. The
  first look is only remembered: boot and a settings change check the instance
  themselves. A ChatGPT account HAL-C2 connects (`HalC2.Codex.ChatGpt`) is left out, as
  its sign-in does its own check.

  The check runs in an unlinked task, so this process stays free for an upgrade to
  suspend. A file that changes while a check runs is checked again after it.
  """

  use GenServer
  require Logger

  @interval_ms :timer.seconds(3)

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  # Options (for tests): `:interval` in place of `:codex_login_check_ms`, and `:check`,
  # the function that checks the instances whose login changed (`check/1`).
  @impl true
  def init(opts) do
    case Keyword.get_lazy(opts, :interval, fn ->
           Application.get_env(:hal_c2, :codex_login_check_ms, @interval_ms)
         end) do
      interval when is_integer(interval) and interval > 0 ->
        {:ok, tasks} = Task.Supervisor.start_link()
        Process.send_after(self(), :look, interval)

        {:ok,
         %{
           interval: interval,
           # No check is the real one (`handle_info(:look, …)`): a stored anonymous
           # fun would point into the code a hot load purges.
           check: Keyword.get(opts, :check),
           tasks: tasks,
           task: nil,
           seen: look()
         }}

      _off ->
        :ignore
    end
  end

  # A state from before the check had a default holds an anonymous fun of the
  # code this load purges; calling it would crash the server.
  @impl true
  def code_change(_old, state, _extra),
    do: {:ok, Map.put(state, :check, HalC2.Upgrade.kept_fun(state[:check]))}

  @impl true
  def handle_info(:look, %{task: nil} = state) do
    Process.send_after(self(), :look, state.interval)
    now = look()

    case for {{id, _path} = key, stamp} <- now, Map.get(state.seen, key, stamp) != stamp, do: id do
      [] ->
        {:noreply, %{state | seen: now}}

      changed ->
        check = state.check || (&check/1)
        task = Task.Supervisor.async_nolink(state.tasks, fn -> check.(changed) end)
        {:noreply, %{state | seen: now, task: task.ref}}
    end
  end

  def handle_info(:look, state) do
    Process.send_after(self(), :look, state.interval)
    {:noreply, state}
  end

  def handle_info({ref, _result}, %{task: ref} = state) do
    Process.demonitor(ref, [:flush])
    {:noreply, %{state | task: nil}}
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, %{task: ref} = state) do
    Logger.warning("checking Codex after its login changed failed: #{inspect(reason)}")
    {:noreply, %{state | task: nil}}
  end

  def handle_info(_other, state), do: {:noreply, state}

  # What each watched login file looks like now, by instance and path: an instance moved
  # to another home is a first look, not a change.
  defp look do
    for id <- ["codex" | HalC2.Settings.instances_of("codex")],
        HalC2.Settings.instance_enabled?(id, "codex"),
        not HalC2.Codex.ChatGpt.managed?(id),
        path = HalC2.Codex.Home.auth_file(id),
        into: %{},
        do: {{id, path}, stamp(path)}
  end

  defp stamp(path) do
    case File.stat(path, time: :posix) do
      {:ok, stat} -> {stat.inode, stat.size, stat.mtime}
      {:error, reason} -> reason
    end
  end

  # The account and limits, then the models that account may use, which are read also when
  # the limits could not be: this change is not looked at again.
  defp check(ids) do
    refresh_limits(ids)
    HalC2.Codex.Provider.load(ids)
    HalC2.Settings.notify_providers()
  end

  defp refresh_limits(ids) do
    HalC2.ProviderUsageLimits.refresh(ids)
  catch
    :exit, reason ->
      Logger.warning("reading Codex's limits after its login changed failed: #{inspect(reason)}")
  end
end
