defmodule HalC2.Subprocess.Scopes do
  @moduledoc """
  A systemd user scope per agent program on Linux (hal-c2/hal-c2#1480).

  Where a systemd user manager is reachable, `HalC2.Subprocess` starts each agent program
  through `systemd-run --user --scope`, which moves itself into a new transient scope and
  execs the program in place, so the program keeps its pid and start time (what
  `HalC2.Subprocess.Orphans` records). Everything the program starts stays in the scope's
  cgroup, including what puts itself in a session of its own, so stopping the scope ends
  all of it. The scope ends with the session, with the program's own exit, and at boot
  (`Orphans`), except for the durable sessions Recovery takes back.

  Scopes sit in a slice per MC home, `halc2_agents_<hash>.slice`, and are named
  `halc2-agent-<hash>-<random>.scope`, so a development MC and the installed one never
  list or stop each other's. A dash in a slice name means nesting, so the slice carries
  none.

  The user manager is probed once per boot (`probe!/0`, from `Orphans`) and the answer is
  kept for `status/0`, which process diagnostics show. Without one (a container, a host
  without lingering, macOS) programs start as before, with the records and marks of
  `Orphans` only.

  Every call to `systemd-run` and `systemctl` goes through the runner in
  `config :hal_c2, :scope_runner`: `:real`, `:disabled` (tests: never a scope), or a module
  with `probe/0`, `wrap_argv/3`, `list_scopes/1`, `stop_scope/2` and `watcher_killer/0`
  that stands in for the user manager (`HalC2.Test.FakeSystemd`).
  """

  @status_key {__MODULE__, :status}
  @expand_key {__MODULE__, :expand_environment_flag}
  @probe_timeout 5_000
  @cmd_timeout 15_000

  @type status :: {:active, String.t()} | {:inactive, String.t()}

  @doc "Probes the user manager for this MC's home, keeps the answer, and returns it."
  @spec probe!() :: status
  def probe! do
    home = home()
    result = probe(home)
    HalC2.PersistentTerm.put(@status_key, {home, result})
    result
  end

  @doc "Forgets the probe, for a clean shutdown of `Orphans` and for tests."
  @spec reset() :: :ok
  def reset do
    :persistent_term.erase(@status_key)
    :persistent_term.erase(@expand_key)
    :ok
  end

  @doc """
  `{:active, slice}` when agents run in scopes, else `{:inactive, why}`. The boot's probe,
  or a probe now when there was none for this home.
  """
  @spec status() :: status
  def status do
    home = home()

    case :persistent_term.get(@status_key, nil) do
      {^home, result} -> result
      _ -> probe!()
    end
  end

  @spec available?() :: boolean
  def available?, do: match?({:active, _}, status())

  @doc "The slice of the MC home `home`. It carries no dash."
  @spec slice(String.t()) :: String.t()
  def slice(home \\ home()), do: "halc2_agents_#{hash(home)}.slice"

  @doc "A new scope name for an agent of the MC home `home`."
  @spec new_unit(String.t()) :: String.t()
  def new_unit(home \\ home()) do
    token = :crypto.strong_rand_bytes(8) |> Base.encode16(case: :lower)
    "halc2-agent-#{hash(home)}-#{token}.scope"
  end

  @doc "`cmd` run in the scope `unit` of this home's slice."
  @spec wrap_argv([String.t()], String.t()) :: [String.t()]
  def wrap_argv(cmd, unit) do
    case runner() do
      :real ->
        systemd_run = System.find_executable("systemd-run") || "systemd-run"
        argv(systemd_run, cmd, unit, slice(), cgroup_v2?(), expand_flag?(systemd_run))

      mod ->
        mod.wrap_argv(cmd, unit, slice())
    end
  end

  @doc false
  # The `systemd-run` argv, pinned in a test. `--expand-environment=no` where systemd-run
  # has it (`expand_flag?`), or it expands `$` in the agent's arguments; before systemd
  # 254 it neither expands nor knows the option. `Delegate=yes` lets a tool in the scope
  # make cgroups of its own (rootless kind, upstream #23913); it needs cgroup v2.
  def argv(systemd_run, cmd, unit, slice, cgroup_v2?, expand_flag?) do
    expand = if expand_flag?, do: ["--expand-environment=no"], else: []
    delegate = if cgroup_v2?, do: ["--property=Delegate=yes"], else: []

    [systemd_run, "--user", "--scope", "--quiet", "--collect"] ++
      expand ++
      ["--unit=#{unit}", "--slice=#{slice}", "--property=TimeoutStopSec=1s"] ++
      delegate ++ ["--" | cmd]
  end

  @doc false
  # Whether a systemd-run whose `--version` printed `text` takes `--expand-environment`,
  # added in systemd 254. An unreadable version gets the flag: a systemd-run that rejects
  # it fails the launch loudly, one that expands `$` unasked would corrupt arguments.
  @spec expand_environment_flag?(String.t()) :: boolean
  def expand_environment_flag?(text) do
    case Regex.run(~r/^systemd (\d+)/, text) do
      [_, version] -> String.to_integer(version) >= 254
      nil -> true
    end
  end

  @doc "The scopes of the MC home `home` the user manager has loaded."
  @spec list(String.t()) :: {:ok, [String.t()]} | {:error, term}
  def list(home \\ home()) do
    case runner() do
      :real -> list_units("halc2-agent-#{hash(home)}-*.scope")
      :disabled -> {:ok, []}
      mod -> mod.list_scopes(slice(home))
    end
  end

  @doc """
  Stops the scope `unit` and everything in it.

  - `:graceful` waits for the stop: SIGTERM, then SIGKILL after a second.
  - `:kill` sends SIGKILL to the whole scope first, for the boot, so nothing it resumes
    races what is left.
  - `:no_block` queues the graceful stop and returns, for a caller that must not wait.
  """
  @spec stop(String.t(), :graceful | :kill | :no_block) :: :ok | {:error, term}
  def stop(unit, mode \\ :graceful) when mode in [:graceful, :kill, :no_block] do
    case runner() do
      :real -> stop_unit(unit, mode)
      :disabled -> :ok
      mod -> mod.stop_scope(unit, mode)
    end
  end

  @doc false
  # What a durable program's watcher runs to end its scope when `cgroup.kill` is not
  # there to write: a test's stand-in, or nothing (the shim then asks systemctl).
  @spec watcher_killer() :: String.t()
  def watcher_killer do
    case runner() do
      mod when mod in [:real, :disabled] -> ""
      mod -> mod.watcher_killer()
    end
  end

  defp probe(home) do
    case {Application.get_env(:hal_c2, :os_type, :os.type()), runner()} do
      {{:unix, :linux}, :disabled} ->
        {:inactive, "systemd user scopes are turned off for this MC"}

      {{:unix, :linux}, :real} ->
        probe_user_manager(home)

      {{:unix, :linux}, mod} ->
        case mod.probe() do
          :ok -> {:active, slice(home)}
          {:error, reason} -> {:inactive, reason}
        end

      _other ->
        {:inactive, "systemd user scopes are only on Linux"}
    end
  end

  defp probe_user_manager(home) do
    cond do
      !System.find_executable("systemd-run") ->
        {:inactive, "systemd-run is not installed"}

      !System.find_executable("systemctl") ->
        {:inactive, "systemctl is not installed"}

      true ->
        case run(["--user", "show-environment"], @probe_timeout) do
          {:ok, _} -> {:active, slice(home)}
          {:error, :timeout} -> {:inactive, "the systemd user manager did not answer"}
          {:error, {_status, out}} -> {:inactive, unreachable(out)}
          {:error, reason} -> {:inactive, unreachable(inspect(reason))}
        end
    end
  end

  defp unreachable(out) do
    case out |> String.split("\n", parts: 2) |> hd() |> String.trim() do
      "" -> "no systemd user manager is reachable"
      line -> "no systemd user manager is reachable: #{line}"
    end
  end

  defp list_units(pattern) do
    args = ~w(--user list-units --type=scope --all --plain --no-legend --no-pager) ++ [pattern]

    with {:ok, out} <- run(args, @cmd_timeout) do
      {:ok,
       for(line <- String.split(out, "\n", trim: true), [unit | _] = String.split(line), do: unit)}
    end
  end

  defp stop_unit(unit, :kill) do
    _ = run(["--user", "kill", "--signal=SIGKILL", unit], @cmd_timeout)
    stop_unit(unit, :graceful)
  end

  defp stop_unit(unit, mode) do
    args = if mode == :no_block, do: ["--no-block"], else: []

    case run(["--user", "stop" | args] ++ [unit], @cmd_timeout) do
      {:ok, _} -> :ok
      # Already gone: the scope ends by itself once its last process has.
      {:error, {5, _}} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp runner, do: Application.get_env(:hal_c2, :scope_runner, :real)

  defp home, do: Path.expand(HalC2.Paths.state_dir())

  defp hash(home) do
    :crypto.hash(:sha256, Path.expand(home)) |> Base.encode16(case: :lower) |> binary_part(0, 12)
  end

  defp cgroup_v2?, do: File.regular?("/sys/fs/cgroup/cgroup.controllers")

  # Asked once per systemd-run path and kept until `reset/0`. The path is
  # `System.find_executable/1`'s, never a client's. Asked in a process of its own, as
  # `run/2` does: the caller is a provider session's start.
  # sobelow_skip ["CI.System"]
  defp expand_flag?(systemd_run) do
    case :persistent_term.get(@expand_key, nil) do
      {^systemd_run, flag?} ->
        flag?

      _ ->
        flag? =
          case isolated(
                 fn -> System.cmd(systemd_run, ["--version"], stderr_to_stdout: true) end,
                 @probe_timeout
               ) do
            {:ok, {out, 0}} -> expand_environment_flag?(out)
            _ -> true
          end

        HalC2.PersistentTerm.put(@expand_key, {systemd_run, flag?})
        flag?
    end
  end

  defp run(args, timeout) do
    case isolated(fn -> System.cmd("systemctl", args, stderr_to_stdout: true) end, timeout) do
      {:ok, {out, 0}} -> {:ok, out}
      {:ok, {out, status}} -> {:error, {status, out}}
      {:error, reason} -> {:error, reason}
    end
  end

  # `fun` in a monitored process that is not linked: `System.cmd` links its port to the
  # process that runs it, and a caller trapping exits (a provider session, which stops on
  # any `:EXIT`) must hear of neither the port nor the runner. Bounded, so a stuck user
  # manager cannot hold the boot or a session's start.
  @doc false
  def isolated(fun, timeout) do
    {runner, ref} = spawn_monitor(fn -> exit({:done, fun.()}) end)

    receive do
      {:DOWN, ^ref, :process, ^runner, {:done, result}} -> {:ok, result}
      {:DOWN, ^ref, :process, ^runner, reason} -> {:error, reason}
    after
      timeout ->
        Process.exit(runner, :kill)

        # `:DOWN` follows a `:kill` at once; the bound keeps this off the waits check.
        receive do
          {:DOWN, ^ref, :process, ^runner, {:done, result}} -> {:ok, result}
          {:DOWN, ^ref, :process, ^runner, _killed} -> {:error, :timeout}
        after
          5_000 ->
            Process.demonitor(ref, [:flush])
            {:error, :timeout}
        end
    end
  end
end
