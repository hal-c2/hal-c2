defmodule HalC2.Test.FakeSystemd do
  @moduledoc """
  Test double for `HalC2.Subprocess.Scopes`'s systemd user manager seam.

  Simulates transient scopes without touching the host's real `systemd --user`:
  - `wrap_argv/4` execs the command in place through a tiny `sh` script that tags
    the process tree with `HAL_C2_FAKE_SCOPE=<unit>` (inherited across `setsid` and
    `setpgid`, preserving PID and start time, passing every argument verbatim) and
    registers `<unit>` under `<dir>/slices/<slice>/<unit>`. The scope's properties are
    in its `wrap` event.
    As `systemd-run --user` does, it fails without the XDG_RUNTIME_DIR the MC has: the
    user manager's socket is there.
  - `list_scopes/1` reads the agents' units under `<dir>/slices/<slice>/` (a real
    listing names `halc2-agent-*`, so terminals' scopes are left out).
  - `stop_scope/2` removes the unit registration and signals only processes whose
    `/proc/<pid>/environ` carries the exact `HAL_C2_FAKE_SCOPE=<unit>` entry. A
    `:no_block` stop is done before it returns too, so tests need not wait for it.
  - `oom_kill/1` is the kernel's out-of-memory kill in a scope and systemd's stop of
    it: SIGKILL to what it holds, and `oom_killed?/1` true until a waiting stop
    (`reset-failed`).
  - `set_slice_properties/2` records the slice's limits as a `slice_properties` event.
  - `watcher_killer/0` provides a helper script invoked by `Durable`'s `@shim`
    watcher when it gives up on a dead MC.
  """

  alias HalC2.Subprocess.Orphans
  alias HalC2.Subprocess.Scopes

  @config_key {__MODULE__, :config}

  def install!(opts \\ []) do
    dir =
      Keyword.get_lazy(opts, :dir, fn ->
        path =
          Path.join(
            System.tmp_dir!(),
            "hal-c2-fake-systemd-#{System.unique_integer([:positive])}"
          )

        File.mkdir_p!(path)
        path
      end)

    File.mkdir_p!(Path.join(dir, "slices"))
    wrapper = write_wrapper!(dir)
    killer = write_killer!(dir)

    prev_runner = Application.get_env(:hal_c2, :scope_runner)
    prev_os = Application.get_env(:hal_c2, :os_type)

    config = %{
      dir: dir,
      wrapper: wrapper,
      killer: killer,
      probe: Keyword.get(opts, :probe, :ok),
      prev_runner: prev_runner,
      prev_os: prev_os
    }

    HalC2.PersistentTerm.put(@config_key, config)
    Application.put_env(:hal_c2, :os_type, Keyword.get(opts, :os_type, {:unix, :linux}))
    Application.put_env(:hal_c2, :scope_runner, __MODULE__)
    Scopes.reset()

    config
  end

  def uninstall! do
    case :persistent_term.get(@config_key, nil) do
      nil ->
        :ok

      %{dir: dir, prev_runner: prev_runner, prev_os: prev_os} ->
        # Clean up any fake scopes still registered by this test.
        for slice <- list_slices(dir),
            {:ok, units} <- [list_scopes(slice)],
            unit <- units do
          stop_scope(unit, :kill)
        end

        if prev_runner == nil,
          do: Application.delete_env(:hal_c2, :scope_runner),
          else: Application.put_env(:hal_c2, :scope_runner, prev_runner)

        if prev_os == nil,
          do: Application.delete_env(:hal_c2, :os_type),
          else: Application.put_env(:hal_c2, :os_type, prev_os)

        :persistent_term.erase(@config_key)
        Scopes.reset()
        File.rm_rf(dir)
        :ok
    end
  end

  def set_probe(result) do
    case :persistent_term.get(@config_key, nil) do
      nil -> :ok
      config -> HalC2.PersistentTerm.put(@config_key, %{config | probe: result})
    end
  end

  @doc "Makes every scope stop return `result` (`{:error, reason}`), or work again (`:ok`)."
  def set_stop(result) do
    case :persistent_term.get(@config_key, nil) do
      nil -> :ok
      config -> HalC2.PersistentTerm.put(@config_key, Map.put(config, :stop, result))
    end
  end

  # A function probe runs on each probe: a test can hold a setup open in it.
  def probe do
    case :persistent_term.get(@config_key, nil) do
      %{probe: probe} when is_function(probe, 0) -> probe.()
      %{probe: result} -> result
      nil -> {:error, "fake systemd not installed"}
    end
  end

  def wrap_argv(cmd, unit, slice, properties) do
    %{dir: dir, wrapper: wrapper} = :persistent_term.get(@config_key)

    record_event(dir, %{
      "event" => "wrap",
      "unit" => unit,
      "slice" => slice,
      "cmd" => cmd,
      "properties" => properties
    })

    [wrapper, unit, slice, dir, System.get_env("XDG_RUNTIME_DIR", "") | cmd]
  end

  def set_slice_properties(slice, properties) do
    case :persistent_term.get(@config_key, nil) do
      nil ->
        {:ok, ""}

      %{dir: dir} ->
        record_event(dir, %{
          "event" => "slice_properties",
          "slice" => slice,
          "properties" => properties
        })

        {:ok, ""}
    end
  end

  @doc """
  The kernel kills what the scope `unit` holds for using too much memory, and systemd
  stops the scope for it (`OOMPolicy=stop`): it stays failed, with `Result=oom-kill`,
  until a waiting stop resets it.
  """
  def oom_kill(unit) do
    %{dir: dir} = :persistent_term.get(@config_key)
    File.mkdir_p!(Path.join(dir, "oom"))
    File.write!(Path.join([dir, "oom", unit]), "")
    record_event(dir, %{"event" => "oom_kill", "unit" => unit})
    kill_tagged_processes(unit, :kill)
    remove_unit_files(dir, unit)
    :ok
  end

  def oom_killed?(unit) do
    case :persistent_term.get(@config_key, nil) do
      nil -> false
      %{dir: dir} -> File.exists?(Path.join([dir, "oom", unit]))
    end
  end

  def list_scopes(slice) do
    case :persistent_term.get(@config_key, nil) do
      nil ->
        {:ok, []}

      %{dir: dir} ->
        slice_dir = Path.join([dir, "slices", slice])

        case File.ls(slice_dir) do
          {:ok, names} ->
            {:ok,
             Enum.filter(
               names,
               &(String.starts_with?(&1, "halc2-agent-") and String.ends_with?(&1, ".scope"))
             )}

          {:error, :enoent} ->
            {:ok, []}

          {:error, reason} ->
            {:error, reason}
        end
    end
  end

  def stop_scope(unit, mode \\ :graceful) do
    case :persistent_term.get(@config_key, nil) do
      nil ->
        :ok

      %{stop: {:error, _} = failure} ->
        failure

      %{dir: dir} ->
        record_event(dir, %{"event" => "stop", "unit" => unit, "mode" => Atom.to_string(mode)})
        remove_unit_files(dir, unit)
        # A waiting stop resets a failed scope, and its result with it.
        if mode != :no_block, do: File.rm(Path.join([dir, "oom", unit]))
        kill_tagged_processes(unit, mode)
        :ok
    end
  end

  def watcher_killer do
    case :persistent_term.get(@config_key, nil) do
      %{killer: killer} -> killer
      nil -> ""
    end
  end

  @doc "All recorded wrap/stop events in the current fake systemd state dir."
  def events do
    case :persistent_term.get(@config_key, nil) do
      nil ->
        []

      %{dir: dir} ->
        case File.read(Path.join(dir, "events.ndjson")) do
          {:ok, text} ->
            text
            |> String.split("\n", trim: true)
            |> Enum.map(&JSON.decode!/1)

          {:error, _} ->
            []
        end
    end
  end

  @doc "PIDs currently alive carrying `HAL_C2_FAKE_SCOPE=<unit>`."
  def tagged_pids(unit) do
    entry = "HAL_C2_FAKE_SCOPE=#{unit}"
    me = System.pid()

    case File.ls("/proc") do
      {:ok, names} ->
        for name <- names,
            name != me,
            name != "1",
            name =~ ~r/^\d+$/,
            has_environ_entry?(name, entry),
            pid = String.to_integer(name),
            not Orphans.gone?(pid),
            do: pid

      {:error, _} ->
        []
    end
  end

  # --- internals ----------------------------------------------------------------------

  defp list_slices(dir) do
    case File.ls(Path.join(dir, "slices")) do
      {:ok, names} -> names
      {:error, _} -> []
    end
  end

  defp remove_unit_files(dir, unit) do
    for slice <- list_slices(dir) do
      File.rm(Path.join([dir, "slices", slice, unit]))
    end
  end

  defp record_event(dir, map) do
    File.write(Path.join(dir, "events.ndjson"), [JSON.encode!(map), ?\n], [:append])
  end

  defp kill_tagged_processes(unit, :no_block), do: kill_tagged_processes(unit, :graceful)

  defp kill_tagged_processes(unit, :graceful) do
    pids = tagged_pids(unit)
    for pid <- pids, do: signal_pid("-TERM", pid)

    if pids != [] do
      await_pids_gone(pids, 40)
      kill_tagged_processes(unit, :kill)
    end
  end

  defp kill_tagged_processes(unit, :kill) do
    pids = tagged_pids(unit)

    if pids != [] do
      for _ <- 1..5, alive = Enum.reject(pids, &Orphans.gone?/1), alive != [] do
        for pid <- alive, do: signal_pid("-KILL", pid)
        Process.sleep(10)
      end

      await_pids_gone(pids, 30)
    end
  end

  defp await_pids_gone(_pids, 0), do: :ok

  defp await_pids_gone(pids, tries) do
    if Enum.all?(pids, &Orphans.gone?/1) do
      :ok
    else
      Process.sleep(10)
      await_pids_gone(pids, tries - 1)
    end
  end

  defp signal_pid(sig, pid) when is_integer(pid) and pid > 1 do
    {runner, ref} =
      spawn_monitor(fn ->
        exit({:ok, System.cmd("kill", [sig, "#{pid}"], stderr_to_stdout: true)})
      end)

    # `kill` returns at once; the bound only keeps a wedged runner from parking a test.
    receive do
      {:DOWN, ^ref, :process, ^runner, _} -> :ok
    after
      30_000 -> raise "kill #{sig} #{pid} did not return"
    end
  end

  defp has_environ_entry?(name, entry) do
    case File.read("/proc/#{name}/environ") do
      {:ok, environ} -> entry in :binary.split(environ, <<0>>, [:global])
      {:error, _} -> false
    end
  end

  defp write_wrapper!(dir) do
    path = Path.join(dir, "fake-systemd-run.sh")

    script = """
    #!/bin/sh
    unit="$1"
    slice="$2"
    state_dir="$3"
    runtime_dir="$4"
    shift 4
    if [ "$runtime_dir" != "${XDG_RUNTIME_DIR-}" ]; then
      echo "Failed to connect to user scope bus via local transport" >&2
      exit 1
    fi
    export HAL_C2_FAKE_SCOPE="$unit"
    mkdir -p "$state_dir/slices/$slice"
    : > "$state_dir/slices/$slice/$unit"
    exec "$@"
    """

    File.write!(path, script)
    File.chmod!(path, 0o755)
    path
  end

  defp write_killer!(dir) do
    path = Path.join(dir, "fake-scope-kill.sh")

    # Kills every process carrying HAL_C2_FAKE_SCOPE=$unit except this helper itself,
    # removes its slice registration, then exits.
    script = """
    #!/bin/sh
    unit="$1"
    [ -n "$unit" ] || exit 0
    state_dir=${0%/*}
    rm -f "$state_dir"/slices/*/"$unit" 2>/dev/null
    me=$$
    for envf in /proc/[0-9]*/environ; do
      pid=${envf#/proc/}
      pid=${pid%/environ}
      [ "$pid" = "$me" ] && continue
      [ "$pid" = "1" ] && continue
      if tr '\\0' '\\n' < "$envf" 2>/dev/null | grep -Fxq "HAL_C2_FAKE_SCOPE=$unit"; then
        kill -KILL "$pid" 2>/dev/null
      fi
    done
    exit 0
    """

    File.write!(path, script)
    File.chmod!(path, 0o755)
    path
  end
end
