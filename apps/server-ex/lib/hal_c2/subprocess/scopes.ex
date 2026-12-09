defmodule HalC2.Subprocess.Scopes do
  @moduledoc """
  Linux systemd user scopes for agent subprocesses (hal-c2/hal-c2#1480).

  On Linux under a reachable systemd user manager, each agent program starts inside a
  transient scope of its own (`systemd-run --user --scope --expand-environment=no`) under
  a slice named from a hash of this MC's home (`halc2_agents_<hash>.slice`, no dashes
  because a dash means slice nesting in systemd). `systemd-run --scope` moves its own
  process into the scope and execs the program in place, so the program keeps its PID
  and `/proc/<pid>/stat` start time.

  Everything the agent starts — including helpers that call `setsid`, browsers, or dev
  servers — inherits the scope's cgroup and ends when the scope is stopped, whether when
  the session ends, when the agent exits, when a durable shim's watcher gives up on a
  dead MC, or at boot reap.

  Probed once per boot and cached in `:persistent_term`. On non-Linux platforms or when
  no systemd user manager is reachable (containers, lingering off, missing binaries),
  the MC falls back to `HalC2.Subprocess.Orphans`'s process-group and mark path and
  exposes the reason through `status/0` (`server.getProcessDiagnostics`).
  """

  @status_key {__MODULE__, :status}
  @probe_timeout 5_000
  @cmd_timeout 15_000

  @type status :: {:active, String.t()} | {:inactive, String.t()}

  @doc """
  Probes whether systemd user scopes can be used for this MC's current home, caches the
  result for this boot, and returns `{:active, slice}` or `{:inactive, reason}`.
  """
  @spec probe!() :: status()
  def probe! do
    state_dir = current_state_dir()
    result = do_probe(state_dir)
    :persistent_term.put(@status_key, {state_dir, result})
    result
  end

  @doc "Clears the cached boot probe (used on clean shutdown and in tests)."
  @spec reset() :: :ok
  def reset do
    :persistent_term.erase(@status_key)
    :ok
  end

  @doc """
  Whether agent scopes are active for this boot: `{:active, slice}` or
  `{:inactive, reason}`. Uses the cached boot probe when it matches this MC's home,
  probing once lazily if not yet probed.
  """
  @spec status() :: status()
  def status do
    state_dir = current_state_dir()

    case :persistent_term.get(@status_key, nil) do
      {^state_dir, result} -> result
      _ -> probe!()
    end
  end

  @doc "Whether agent scopes are active for this boot."
  @spec available?() :: boolean()
  def available?, do: match?({:active, _}, status())

  @doc "The systemd slice name for this MC's home (or `state_dir`). Contains no dashes."
  @spec slice(String.t()) :: String.t()
  def slice(state_dir \\ current_state_dir()), do: "halc2_agents_#{home_hash(state_dir)}.slice"

  @doc "A fresh transient scope unit name for an agent started by this MC."
  @spec new_unit(String.t()) :: String.t()
  def new_unit(state_dir \\ current_state_dir()) do
    token = :crypto.strong_rand_bytes(8) |> Base.encode16(case: :lower)
    "halc2-agent-#{home_hash(state_dir)}-#{token}.scope"
  end

  @doc """
  Wraps `cmd` (an argv list `[executable | args]`) to run inside `unit` under `slice`.
  """
  @spec wrap_argv([String.t()], String.t(), String.t()) :: [String.t()]
  def wrap_argv(cmd, unit, slice) when is_list(cmd) and is_binary(unit) and is_binary(slice) do
    case runner() do
      :real ->
        systemd_run = System.find_executable("systemd-run") || "systemd-run"
        real_wrap_argv(systemd_run, cmd, unit, slice, cgroup_v2?())

      mod when is_atom(mod) ->
        mod.wrap_argv(cmd, unit, slice)
    end
  end

  @doc false
  # Pure builder for `systemd-run --user --scope` argv, pinned in unit tests.
  def real_wrap_argv(systemd_run, cmd, unit, slice, cgroup_v2?) do
    delegate = if cgroup_v2?, do: ["--property=Delegate=yes"], else: []

    [
      systemd_run,
      "--user",
      "--scope",
      "--quiet",
      "--collect",
      "--expand-environment=no",
      "--unit=#{unit}",
      "--slice=#{slice}",
      "--property=TimeoutStopSec=1s"
    ] ++ delegate ++ ["--"] ++ cmd
  end

  @doc "Lists scope units currently in `slice` (this MC's home slice by default)."
  @spec list_scopes(String.t()) :: {:ok, [String.t()]} | {:error, term()}
  def list_scopes(slice \\ slice()) do
    case runner() do
      :real -> real_list_scopes(slice)
      :disabled -> {:ok, []}
      mod when is_atom(mod) -> mod.list_scopes(slice)
    end
  end

  @doc """
  Stops `unit` and every process in its cgroup.

  - `:graceful` (default): asks systemd to stop the scope (`SIGTERM`, then `SIGKILL`
    after `TimeoutStopSec`).
  - `:kill`: sends `SIGKILL` to the whole scope immediately, then stops the unit so it
    unloads cleanly. Used at boot reap so nothing races a resuming thread.
  """
  @spec stop(String.t(), :graceful | :kill) :: :ok | {:error, term()}
  def stop(unit, mode \\ :graceful) when is_binary(unit) and mode in [:graceful, :kill] do
    case runner() do
      :real -> real_stop_scope(unit, mode)
      :disabled -> :ok
      mod when is_atom(mod) -> mod.stop_scope(unit, mode)
    end
  end

  @doc false
  # Path to an executable a durable shim's watcher invokes when a fake runner is active
  # in tests; empty string in production, where the shim writes `cgroup.kill` directly.
  @spec watcher_killer() :: String.t()
  def watcher_killer do
    case runner() do
      mod when is_atom(mod) and mod not in [:real, :disabled] ->
        if function_exported?(mod, :watcher_killer, 0), do: mod.watcher_killer(), else: ""

      _ ->
        ""
    end
  end

  # --- probing ------------------------------------------------------------------------

  defp do_probe(state_dir) do
    case os_type() do
      {:unix, :linux} ->
        probe_linux(state_dir)

      {:unix, :darwin} ->
        {:inactive, "systemd user scopes are only available on Linux (macOS uses process groups)"}

      {:win32, _} ->
        {:inactive, "systemd user scopes are only available on Linux"}

      other ->
        {:inactive, "systemd user scopes are only available on Linux (#{inspect(other)})"}
    end
  end

  defp probe_linux(state_dir) do
    case runner() do
      :disabled ->
        {:inactive, "systemd user scopes are disabled in this environment"}

      :real ->
        real_probe(state_dir)

      mod when is_atom(mod) ->
        case mod.probe() do
          :ok -> {:active, slice(state_dir)}
          {:error, reason} -> {:inactive, reason}
        end
    end
  end

  defp real_probe(state_dir) do
    cond do
      is_nil(System.find_executable("systemd-run")) ->
        {:inactive, "systemd-run is not installed"}

      is_nil(System.find_executable("systemctl")) ->
        {:inactive, "systemctl is not installed"}

      true ->
        case run_cmd("systemctl", ["--user", "show-environment"], @probe_timeout) do
          {:ok, _out} ->
            {:active, slice(state_dir)}

          {:error, :timeout} ->
            {:inactive, "systemd user manager did not respond"}

          {:error, detail} ->
            {:inactive, format_probe_error(detail)}
        end
    end
  end

  defp format_probe_error({:status, _code, out}), do: format_probe_error(out)

  defp format_probe_error(msg) when is_binary(msg) do
    case first_line(msg) do
      "" -> "systemd user manager is not reachable"
      line -> "systemd user manager is not reachable: #{line}"
    end
  end

  defp format_probe_error(other),
    do: "systemd user manager is not reachable: #{inspect(other)}"

  # --- real systemctl operations ------------------------------------------------------

  defp real_list_scopes(slice) do
    args = [
      "--user",
      "list-dependencies",
      "--reverse",
      "--plain",
      "--no-legend",
      "--no-pager",
      slice
    ]

    case run_cmd("systemctl", args, @cmd_timeout) do
      {:ok, out} -> {:ok, parse_slice_scopes(out)}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc false
  # Parses `systemctl --user list-dependencies --reverse --plain --no-legend --no-pager <slice>`.
  def parse_slice_scopes(output) when is_binary(output) do
    output
    |> String.split("\n", trim: true)
    |> Enum.flat_map(fn line ->
      case Regex.run(~r/([A-Za-z0-9:_@.-]+\.scope)\s*$/, line) do
        [_, unit] -> [unit]
        _ -> []
      end
    end)
    |> Enum.uniq()
  end

  defp real_stop_scope(unit, :graceful) do
    case run_cmd("systemctl", ["--user", "stop", unit], @cmd_timeout) do
      {:ok, _} -> :ok
      {:error, {:status, 5, _}} -> :ok
      {:error, {:status, _code, out}} -> if(not_loaded?(out), do: :ok, else: {:error, out})
      {:error, reason} -> {:error, reason}
    end
  end

  defp real_stop_scope(unit, :kill) do
    _ = run_cmd("systemctl", ["--user", "kill", "--signal=SIGKILL", unit], @cmd_timeout)
    real_stop_scope(unit, :graceful)
  end

  defp not_loaded?(out) when is_binary(out) do
    down = String.downcase(out)
    String.contains?(down, "not loaded") or String.contains?(down, "not found")
  end

  defp not_loaded?(_), do: false

  # --- helpers ------------------------------------------------------------------------

  defp runner, do: Application.get_env(:hal_c2, :scope_runner, :real)

  defp os_type, do: Application.get_env(:hal_c2, :os_type, :os.type())

  defp current_state_dir, do: Path.expand(HalC2.Paths.state_dir())

  defp home_hash(state_dir) do
    :crypto.hash(:sha256, Path.expand(state_dir))
    |> Base.encode16(case: :lower)
    |> binary_part(0, 12)
  end

  defp cgroup_v2?, do: File.regular?("/sys/fs/cgroup/cgroup.controllers")

  defp first_line(text), do: text |> String.split(~r/\r?\n/, parts: 2) |> hd() |> String.trim()

  # Runs an external command in a process of its own with a bounded timeout so a caller
  # trapping exits never receives the port's `{:EXIT, port, :normal}` and a wedged
  # user manager cannot hang boot.
  defp run_cmd(executable, args, timeout) do
    {pid, ref} =
      spawn_monitor(fn ->
        exit({:cmd, exec_cmd(executable, args)})
      end)

    receive do
      {:DOWN, ^ref, :process, ^pid, {:cmd, outcome}} ->
        outcome

      {:DOWN, ^ref, :process, ^pid, reason} ->
        {:error, reason}
    after
      timeout ->
        Process.exit(pid, :kill)
        Process.demonitor(ref, [:flush])
        {:error, :timeout}
    end
  end

  defp exec_cmd(executable, args) do
    case System.cmd(executable, args, stderr_to_stdout: true) do
      {out, 0} -> {:ok, out}
      {out, status} -> {:error, {:status, status, out}}
    end
  rescue
    e -> {:error, Exception.message(e)}
  end
end
