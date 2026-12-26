defmodule HalC2.Test.Storage do
  import HalC2.Test.Shell, only: [sh: 1]

  @moduledoc """
  The scenario's user and their HAL-C2 directories, for
  `features/mc/platform/storage-layout.feature`, `storage-migration.feature` and
  the storage scenarios of `mc-startup.feature`.

  `user/2` makes the scenario's `/home/sam` (`HalC2.Test.Mc.Host`) the user's home
  and clears every XDG, HAL-C2 and old-home variable, so the MC resolves its
  directories as a release would for that user and never reaches the real user's
  files. `start/2` then starts the MC as a release (or a checkout) starts it,
  migrating on the way, and refuses to start if any directory it could write or
  read is outside the scenario.
  """

  import ExUnit.Assertions

  alias HalC2.Paths
  alias HalC2.Test.Mc
  alias HalC2.Test.Mc.{Host, World}

  @env ~w(XDG_CONFIG_HOME XDG_DATA_HOME XDG_STATE_HOME XDG_CACHE_HOME XDG_RUNTIME_DIR
          HAL_C2_HOME HAL_C2_MC_HOME HALC2_HOME T3CODE_HOME T3_HOME HAL_C2_NO_MIGRATE
          APPDATA LOCALAPPDATA)

  @doc """
  A `platform` ("Linux", "macOS" or "Windows") user with no XDG variables and no
  HAL-C2 home; idempotent. Captures the MC's log (info and up, from the test
  process, where the migration runs).
  """
  def user(context, platform \\ "Linux")
  def user(%{storage_user: _} = context, _platform), do: context

  def user(context, platform) do
    for name <- @env, do: World.put_os_env(name, nil)
    home = Host.home(context)
    World.put_app_env(:migrate, true)
    World.put_app_env(:home, Application.get_env(:hal_c2, :home))
    World.put_app_env(:service_user_home, home)

    World.put_app_env(
      :service_platform,
      case platform do
        "macOS" -> {:unix, :darwin}
        "Windows" -> {:win32, :nt}
        _ -> {:unix, :linux}
      end
    )

    context = World.capture_log(context)
    log_info()
    ExUnit.Callbacks.on_exit(fn -> :persistent_term.erase({HalC2.Environment, :id}) end)
    mc = Map.merge(context.mc, %{spec: nil, migration: [copy_file: &copy/2]})
    Map.merge(context, %{storage_user: %{platform: platform, home: home}, mc: mc})
  end

  # Migration reports at info, below the test config's level: the scenario's log
  # takes info while the console stays at warning.
  defp log_info do
    %{level: primary} = :logger.get_primary_config()
    {:ok, %{level: console}} = :logger.get_handler_config(:default)
    :ok = :logger.update_handler_config(:default, :level, :warning)
    :ok = :logger.update_primary_config(%{level: :info})

    ExUnit.Callbacks.on_exit(fn ->
      :logger.update_primary_config(%{level: primary})
      :logger.update_handler_config(:default, :level, console)
    end)
  end

  @doc """
  Where a feature's path really is: `%APPDATA%` and `%LOCALAPPDATA%` are the
  Windows user's, a drive path stays as it is, the rest is `Host.path/2`.
  """
  def path(_context, "%APPDATA%" <> rest), do: "C:\\Users\\sam\\AppData\\Roaming" <> rest
  def path(_context, "%LOCALAPPDATA%" <> rest), do: "C:\\Users\\sam\\AppData\\Local" <> rest
  def path(_context, <<drive, ":\\", _::binary>> = path) when drive in ?A..?Z, do: path
  def path(context, path), do: Host.path(context, path)

  @doc """
  Where the MC keeps a feature's path in HAL-C2's own directories: the MC's
  files are under an `elixir` level in each kind (`HalC2.Paths`), so
  `~/.local/state/hal-c2/migrated-from.json` is the MC's
  `~/.local/state/hal-c2/elixir/migrated-from.json`.
  """
  def mc_path(context, feature_path) do
    real = path(context, feature_path)
    app = app_dirs()

    Enum.find_value([:config, :data, :state, :cache], real, fn kind ->
      base = Map.fetch!(app, kind)

      case Path.relative_to(real, base) do
        ^real -> nil
        "." -> nil
        "elixir" <> _ -> real
        rest -> Path.join([base, "elixir", rest])
      end
    end)
  end

  @doc "HAL-C2's own directories for the MC's current `:home` and environment."
  def app_dirs do
    env = System.get_env()

    case Application.get_env(:hal_c2, :home) do
      {:root, dir} -> Paths.app_dirs(dir, env, Paths.user_home())
      :dev -> Paths.app_dirs(nil, env, Paths.user_home(), Paths.platform(), "hal-c2-dev")
      _ -> Paths.app_dirs(nil, env, Paths.user_home())
    end
  end

  @doc "The `:hal_c2` config an MC boots with in `env` (`:dev` a checkout, `:prod` a release)."
  def boot_config(env, project_dir \\ project_dir()) do
    config = Path.join(project_dir, "config")
    base = Config.Reader.read!(Path.join(config, "config.exs"), env: env, target: :host)
    runtime = Config.Reader.read!(Path.join(config, "runtime.exs"), env: env, target: :host)
    Config.Reader.merge(base, runtime)[:hal_c2]
  end

  @doc "This app's directory (`apps/server-ex`)."
  def project_dir, do: Path.dirname(Mix.Project.project_file())

  @doc "The `:home` a release boots with in the current environment."
  def release_spec, do: boot_config(:prod)[:home]

  @doc """
  Starts the MC as `boot` (`:release`, or a `boot_config/2` keyword list) would
  start it, as the scenario's user: migrating if the build allows, then the MC's
  services. The scenario's files are snapshotted first (once) so steps can tell
  what the MC wrote.
  """
  def start(context, boot \\ :release) do
    context = user(context)
    boot = if boot == :release, do: boot_config(:prod), else: boot
    Application.put_env(:hal_c2, :migrate, Keyword.get(boot, :migrate, true))
    spec = boot[:home]
    guard!(context, spec)
    context = Map.put_new_lazy(context, :baseline, fn -> snapshot(fs(context)) end)
    Process.put({__MODULE__, :copies}, [])
    mc = Mc.restart(%{context.mc | spec: spec})
    %{context | mc: mc, clients: %{}}
  end

  @doc "`start/2` for an MC that has no data directory of its own yet."
  def first_start(context, boot \\ :release) do
    context = user(context)
    refute File.exists?(app_dirs().data), "HAL-C2 already has a data directory"
    start(context, boot)
  end

  @doc "Restarts the MC on the same `:home`; the copies list starts over."
  def restart(context) do
    Process.put({__MODULE__, :copies}, [])
    %{context | mc: Mc.restart(context.mc), clients: %{}}
  end

  @doc """
  Runs `mix hal_c2.pair` from the other profile than the one
  the scenario's server runs in (`context.running_profile`, nil for the installed one
  or `:dev`): a checkout while the installed server runs, and the other way round, so
  finding the server is the command's own doing. The lines it printed are
  `context.pair_output`.
  """
  def pair(context) do
    running = context.running_profile
    other = if running == nil, do: :dev, else: nil
    store = HalC2.Store.home_path()
    context = pair_from(context, other, [])
    refute Paths.mc_dirs(other, System.get_env(), Paths.user_home()).data == Path.dirname(store)
    context
  end

  @doc """
  Runs `mix hal_c2.pair` from a checkout with `args` (`["--release"]` for the installed
  server's link), whichever server the scenario runs, with the `:home` a checkout's
  config gives it in the scenario's environment: what it printed, or
  `{:error, message}`, is `context.pair_output`.
  """
  def pair_checkout(context, args), do: pair_from(context, boot_config(:dev)[:home], args)

  @doc "`pair_checkout/2` with `--release`."
  def pair_release(context), do: pair_checkout(context, ["--release"])

  @doc """
  Runs the installed MC's own `pair` command (`hal-c2-service pair`: a release, so no
  Mix, and the `:home` a release's config gives it in the scenario's environment)
  whichever server the scenario runs.
  """
  def pair_from_release(context) do
    previous = System.get_env("RELEASE_ROOT")
    System.put_env("RELEASE_ROOT", Path.join(fs(context), "release"))

    try do
      pair_from(context, release_spec(), [])
    after
      if previous,
        do: System.put_env("RELEASE_ROOT", previous),
        else: System.delete_env("RELEASE_ROOT")
    end
  end

  defp pair_from(context, profile, args) do
    guard!(context, profile)
    previous = Application.get_env(:hal_c2, :home)
    Application.put_env(:hal_c2, :home, profile)

    lines =
      try do
        lines = Mc.run_task(Mix.Tasks.HalC2.Pair, args)
        # The command reads the home it finds without moving the caller's.
        assert Application.get_env(:hal_c2, :home) == profile
        lines
      after
        Application.put_env(:hal_c2, :home, previous)
      end

    Map.put(context, :pair_output, lines)
  end

  @doc """
  Leaves the runtime record a second server would, in the other profile than the one
  the scenario's server runs in: alive (this process), at an address nothing answers
  on. Only the record, as a tool looking for a running server reads nothing else.
  """
  def running_beside(context) do
    other = if context.running_profile == nil, do: :dev, else: nil
    guard!(context, other)
    state = Paths.mc_dirs(other, System.get_env(), Paths.user_home()).state
    File.mkdir_p!(state)

    record = %{
      "version" => 1,
      "pid" => String.to_integer(System.pid()),
      "port" => 1,
      "origin" => "http://127.0.0.1:1",
      "startedAt" => DateTime.utc_now() |> DateTime.to_iso8601()
    }

    File.write!(Path.join(state, "server-runtime.json"), JSON.encode!(record) <> "\n")
    context
  end

  # Every directory the MC may write to or migrate from is inside the scenario.
  defp guard!(context, spec) do
    fs = fs(context) <> "/"
    home = Paths.user_home()
    assert String.starts_with?(home, fs), "HOME is #{home}"
    env = System.get_env()

    for dir <- Map.values(Paths.mc_dirs(spec, env, home)) ++ Paths.legacy_candidates(env, home),
        do: assert(String.starts_with?(dir, fs), "#{dir} is outside the scenario")
  end

  @doc "The scenario's filesystem root (`/` of `Host.path/2`)."
  def fs(context), do: Host.root(context)

  @doc "The migration's file copy: records each source, then copies."
  def copy(from, to) do
    Process.put({__MODULE__, :copies}, [from | Process.get({__MODULE__, :copies}, [])])
    File.copy!(from, to)
    :ok
  end

  @doc "Every file the migration copied since the MC last started, oldest first."
  def copies, do: Enum.reverse(Process.get({__MODULE__, :copies}, []))

  @doc """
  Every file and directory under `dir` as `relative path => {type, mode, sha256}`,
  without following links; unreadable files are `:unreadable`.
  """
  def snapshot(dir) do
    if File.dir?(dir), do: walk(dir, dir, %{}), else: %{}
  end

  defp walk(root, dir, acc) do
    case File.ls(dir) do
      {:ok, names} ->
        Enum.reduce(names, acc, fn name, acc ->
          path = Path.join(dir, name)
          %File.Stat{type: type, mode: mode} = File.lstat!(path)
          rel = Path.relative_to(path, root)

          case type do
            :directory ->
              walk(root, path, Map.put(acc, rel, {:directory, mode}))

            :regular ->
              hash =
                case File.read(path) do
                  {:ok, bytes} -> :crypto.hash(:sha256, bytes)
                  {:error, _} -> :unreadable
                end

              Map.put(acc, rel, {:regular, mode, hash})

            other ->
              Map.put(acc, rel, {other, mode})
          end
        end)

      {:error, _} ->
        acc
    end
  end

  @doc "The part of the scenario's first snapshot under `real` (a path under the scenario)."
  def baseline(context, real) do
    prefix = Path.relative_to(real, fs(context))

    for {rel, entry} <- context[:baseline] || %{},
        rel == prefix or String.starts_with?(rel, prefix <> "/"),
        rel != prefix,
        into: %{},
        do: {Path.relative_to(rel, prefix), entry}
  end

  @doc """
  Runs `fun` against an MC with every file in `dir` (the layout tests use), as an
  old install or an already running HAL-C2 left it. The scenario's MC is stopped
  meanwhile and stays stopped; threads and projects `fun` makes stay known by title.
  """
  def seed_mc(context, dir, fun) do
    old_spec = Application.get_env(:hal_c2, :home)
    Mc.stop(context.mc)
    :persistent_term.erase({HalC2.Environment, :id})
    seeded = Mc.start(dir) |> Map.put(:home, context.mc.home)
    seed = fun.(%{context | mc: seeded, clients: %{}})
    Mc.stop(seeded)
    :persistent_term.erase({HalC2.Environment, :id})
    Application.put_env(:hal_c2, :home, old_spec)
    Map.merge(context, Map.take(seed, [:projects, :threads, :worktree, :fakes]))
  end

  @doc "Asserts `real` is as the scenario left it before the MC started (or absent)."
  def assert_untouched(context, real) do
    case context[:baseline] do
      nil ->
        refute File.exists?(real) and snapshot(real) != %{}, "#{real} was written to"

      baseline ->
        rel = Path.relative_to(real, fs(context))

        if Map.has_key?(baseline, rel),
          do: assert(snapshot(real) == baseline(context, real)),
          else: refute(File.exists?(real), "#{real} was created")
    end
  end

  @doc """
  Starts the MC from a checkout of this app (its config files, as a developer's
  checkout has them) under the user's home, as `mix hal_c2.server` starts it there:
  the main checkout (`:checkout`) or a linked worktree of it (`:worktree`), with
  the command-line `args` the task reads its home from (`HalC2.Paths.home_flags/1`).
  """
  def start_checkout(context, kind, args \\ []) do
    context = user(context)
    main = path(context, "~/code/hal-c2")

    checkout = if kind == :worktree, do: path(context, "~/code/hal-c2-feature"), else: main

    File.mkdir_p!(main)
    World.git!(main, ~w(init -q -b main))

    World.git!(
      main,
      ~w(-c user.email=dev@example.com -c user.name=Dev commit -q --allow-empty -m init)
    )

    if kind == :worktree,
      do: World.git!(main, ["worktree", "add", "-q", "-b", "feature", checkout])

    config = Path.join(checkout, "apps/server-ex/config")
    File.mkdir_p!(config)

    for file <- Path.wildcard(Path.join([project_dir(), "config", "*.exs"])),
        do: File.cp!(file, Path.join(config, Path.basename(file)))

    boot = boot_config(:dev, Path.dirname(config))
    # The task puts a flag's home over the one the config read.
    {:ok, home, []} = Paths.home_flags(args)
    boot = if home, do: Keyword.put(boot, :home, home), else: boot
    context |> Map.put(:checkout, checkout) |> start(boot)
  end

  @doc """
  Starts the MC as the release's start command does with the command-line `args`
  (`bin/hal_c2 start <args>`): its script sources bin/hal-c2-data-dir with them,
  which turns a `--home-dir` or `--base-dir` into the variable the MC reads, and
  works out the data directory the cluster's TLS options go in. That directory is
  the one the MC then uses.
  """
  def start_release(context, args) do
    context = user(context)
    script = Path.join(project_dir(), "rel/overlays/bin/hal-c2-data-dir")

    {out, 0} =
      System.cmd(
        "sh",
        [
          "-c",
          ~S|. "$0"; printf '%s\n%s\n%s\n' "${HAL_C2_MC_HOME-}" "${HAL_C2_HOME-}" "$hal_c2_data"|,
          script,
          "start" | args
        ]
      )

    [mc_home, home, data] = String.split(out, "\n", trim: false) |> Enum.take(3)
    World.put_os_env("HAL_C2_MC_HOME", if(mc_home != "", do: mc_home))
    World.put_os_env("HAL_C2_HOME", if(home != "", do: home))
    context = start(context)
    assert Paths.data_dir() == data
    context
  end

  # --- background services ---------------------------------------------------------

  @doc """
  systemctl, loginctl and launchctl stand-ins on PATH (`fake_service_manager/1`).
  Returns their call log.
  """
  def service_manager(%{service_tools: log} = _context), do: log

  def service_manager(context) do
    bin = Mc.tmp_dir(context.mc, "service-bin")
    log = fake_service_manager(bin)
    World.put_os_env("PATH", bin <> ":" <> System.get_env("PATH"))
    log
  end

  @doc """
  Writes systemctl, loginctl, launchctl and schtasks stand-ins into `bin` and returns the file
  they log each call that changes something to. Read-only questions (the user
  manager's environment, linger, is-enabled, is-active) are answered from state
  files beside them and not logged (`activating`, a unit still starting, is set only
  by `service_state/3`): `enabled`, `active` and `linger` follow what
  the service manager was asked to do, and `service_state/3` can set or clear
  them, or `no-user-manager` and `no-logind` to make those questions fail.
  `stop-fails` makes the stop of an active unit (or a loaded agent's bootout) fail,
  `reap-stop-fails` makes the reaper's stop or bootout fail while it runs, and
  `reap-service-stop-fails` makes only the stop of systemd's reap service fail,
  `start-fails` makes the gateway's restart (or its agent's bootstrap) fail,
  `reap-start-fails` makes the reaper's start (or its agent's bootstrap) fail, and
  `not-loaded` makes systemd answer a stop as a unit it does not have,
  `no-unit` makes it answer a disable likewise, `boot-out-esrch` makes launchctl's bootout
  of a loaded agent exit 3 as if it had none,
  `start-limit-hit` makes systemd refuse to start a unit it throttled until
  `reset-failed`, and `linger-fails` makes `loginctl enable-linger` fail as for a user
  who may not. `start-fails-once` makes the service's next start (or its agent's
  bootstrap) fail, and `no-session` makes logind not know the user until lingering is on.
  A `runtime-dir` file makes systemd answer only a call whose XDG_RUNTIME_DIR is what it
  holds, and `main-pid` holds the process the service runs as. launchctl's
  agent is `loaded` between a bootstrap and a bootout, and a job it is given (`submit`)
  runs at once. With `ends-caller`, a bootout from outside such a job is the last call that
  counts: it stops the agent and the terminal that asked, whose later calls fail. The reaper's state is its
  own, `reap-active` (systemd's timer, from `enable --now` or `start` to a stop or disable) and
  `reap-loaded` (launchd's agent).
  """
  def fake_service_manager(bin) do
    log = Path.join(bin, "calls.log")

    File.write!(Path.join(bin, "systemctl"), """
    #!/bin/sh
    state=#{sh(bin)}
    [ -f "$state/runtime-dir" ] && [ "${XDG_RUNTIME_DIR-}" != "$(cat "$state/runtime-dir")" ] &&
      { echo "Failed to connect to user scope bus via local transport"; exit 1; }
    case "$2" in
      show-environment) [ -f "$state/no-user-manager" ] && exit 1; exit 0 ;;
      show) case "$*" in *MainPID*) cat "$state/main-pid" 2>/dev/null || echo 0; exit 0 ;; *podman.socket*) ;; *LoadState*) [ -f "$state/no-unit" ] && echo not-found || echo loaded; exit 0 ;; esac ;;
      is-enabled) [ -f "$state/enabled" ] && { echo enabled; exit 0; }; echo disabled; exit 1 ;;
      is-active) [ -f "$state/no-user-manager" ] && exit 1
                 [ -f "$state/active" ] && { echo active; exit 0; }
                 [ -f "$state/activating" ] && { echo activating; exit 3; }; echo inactive; exit 3 ;;
    esac
    # The user's Podman: its unit is installed with `podman-unit`, runs while
    # `podman-socket-active` and starts at login with `podman-socket-enabled`;
    # starting its socket fails with `podman-socket-fails`, enabling it with
    # `podman-enable-fails`.
    case "$*" in
      *podman.socket*)
        if [ "$2" = show ]; then
          [ -f "$state/podman-unit" ] && echo loaded || echo not-found
          [ -f "$state/podman-socket-enabled" ] && echo enabled || echo disabled
          exit 0
        fi
        echo "systemctl $*" >> #{sh(log)}
        case "$2" in
          start) [ -f "$state/podman-socket-fails" ] && { echo "Job for podman.socket failed."; exit 1; }
                 touch "$state/podman-socket-active" ;;
          stop) rm -f "$state/podman-socket-active" ;;
          enable) [ -f "$state/podman-enable-fails" ] && { echo "Failed to enable unit."; exit 1; }
                  touch "$state/podman-socket-enabled" ;;
          disable) rm -f "$state/podman-socket-enabled"
                   [ "$3" = --now ] && rm -f "$state/podman-socket-active" ;;
        esac
        exit 0 ;;
    esac
    echo "systemctl $*" >> #{sh(log)}
    case "$*" in
      *-reap.*)
        case "$2" in
          enable|start) [ -f "$state/reap-start-fails" ] && exit 1; touch "$state/reap-active" ;;
          stop) [ -f "$state/reap-service-stop-fails" ] && [ "$3" = "${3%.timer}" ] && exit 1
                [ -f "$state/reap-stop-fails" ] && [ -f "$state/reap-active" ] && exit 1
                rm -f "$state/reap-active" ;;
          disable) rm -f "$state/reap-active" ;;
        esac
        exit 0 ;;
    esac
    case "$2" in
      enable) touch "$state/enabled" ;;
      reset-failed) rm -f "$state/start-limit-hit" ;;
      restart|start) [ -f "$state/start-fails" ] && exit 1
                     [ -f "$state/start-fails-once" ] && { rm "$state/start-fails-once" "$state/active"; echo "Job failed."; exit 1; }
                     [ -f "$state/start-limit-hit" ] && { echo "Job for $4 failed: start-limit-hit."; exit 1; }
                     touch "$state/active" ;;
      stop)
        [ -f "$state/stop-fails" ] && [ -f "$state/active" ] && exit 1
        [ -f "$state/not-loaded" ] && [ ! -f "$state/active" ] && { echo "Unit $3 not loaded."; exit 5; }
        rm -f "$state/active" ;;
      disable)
        [ -f "$state/no-unit" ] && { echo "Failed to disable unit: Unit $4 does not exist."; exit 1; }
        [ -f "$state/disable-fails" ] && exit 1
        rm -f "$state/enabled" "$state/active" ;;
    esac
    exit 0
    """)

    File.write!(Path.join(bin, "loginctl"), """
    #!/bin/sh
    state=#{sh(bin)}
    case "$1" in
      show-user)
        [ -f "$state/no-logind" ] && exit 1
        [ -f "$state/no-session" ] && [ ! -f "$state/linger" ] && exit 1
        [ -f "$state/linger" ] && echo yes || echo no
        exit 0 ;;
    esac
    echo "loginctl $*" >> #{sh(log)}
    case "$1" in
      enable-linger) [ -f "$state/no-logind" ] && { echo "Could not enable linger: Connection refused"; exit 1; }
                     [ -f "$state/linger-fails" ] && { echo "Access denied"; exit 1; }
                     touch "$state/linger" ;;
    esac
    exit 0
    """)

    # launchctl exits with the errno it failed on: ESRCH (3) boots out an agent it
    # does not have, and `print` exits 113 for one.
    File.write!(Path.join(bin, "launchctl"), """
    #!/bin/sh
    state=#{sh(bin)}
    agent=loaded
    [ -f "$state/caller-ended" ] && [ -z "${FAKE_LAUNCHD_JOB-}" ] && exit 1
    case "$*" in *.reap|*.reap.plist) agent=reap-loaded ;; esac
    case "$1" in
      print) [ -f "$state/$agent" ] && {
               [ -f "$state/main-pid" ] && printf '\\tpid = %s\\n' "$(cat "$state/main-pid")"; exit 0; }; echo "Could not find service"; exit 113 ;;
    esac
    echo "launchctl $*" >> #{sh(log)}
    case "$1" in
      bootout)
        if [ "$agent" = reap-loaded ]; then
          [ -f "$state/reap-loaded" ] || { echo "Boot-out failed: 3: No such process"; exit 3; }
          [ -f "$state/reap-stop-fails" ] && { echo "Boot-out failed: 5: Input/output error"; exit 5; }
          rm -f "$state/reap-loaded"; exit 0
        fi
        [ -f "$state/loaded" ] || { echo "Boot-out failed: 3: No such process"; exit 3; }
        [ -f "$state/boot-out-esrch" ] && { echo "Boot-out failed: 3: No such process"; exit 3; }
        [ -f "$state/stop-fails" ] && { echo "Boot-out failed: 5: Input/output error"; exit 5; }
        rm -f "$state/loaded"
        [ -f "$state/ends-caller" ] && [ -z "${FAKE_LAUNCHD_JOB-}" ] && touch "$state/caller-ended" ;;
      submit) shift 4; FAKE_LAUNCHD_JOB=1 "$@" ;;
      bootstrap)
        [ "$agent" = loaded ] && [ -f "$state/start-fails-once" ] && { rm "$state/start-fails-once"; echo "Bootstrap failed: 5: Input/output error"; exit 5; }
        [ "$agent" = loaded ] && [ -f "$state/start-fails" ] && { echo "Bootstrap failed: 5: Input/output error"; exit 5; }
        [ "$agent" = reap-loaded ] && [ -f "$state/reap-start-fails" ] && { echo "Bootstrap failed: 5: Input/output error"; exit 5; }
        touch "$state/$agent" ;;
    esac
    exit 0
    """)

    # Windows' Task Scheduler: a task exists between `/Create` and `/Delete`, and runs
    # (`active`) between `/Run` and `/End`.
    File.write!(Path.join(bin, "schtasks"), """
    #!/bin/sh
    state=#{sh(bin)}
    missing="ERROR: The system cannot find the file specified."
    case "$1" in
      /Query) [ -f "$state/task" ] && exit 0; echo "$missing"; exit 1 ;;
    esac
    echo "schtasks $*" >> #{sh(log)}
    case "$1" in
      /Create) touch "$state/task" ;;
      /Run) [ -f "$state/task" ] || { echo "$missing"; exit 1; }
            [ -f "$state/start-fails" ] && { echo "ERROR: Access is denied."; exit 1; }
            [ -f "$state/start-fails-once" ] && { rm "$state/start-fails-once"; echo "ERROR: Access is denied."; exit 1; }
            touch "$state/active" ;;
      /End) [ -f "$state/active" ] || { echo "ERROR: The task is not running."; exit 1; }
            rm -f "$state/active" ;;
      /Delete) [ -f "$state/task" ] || { echo "$missing"; exit 1; }
               rm -f "$state/task" "$state/active" ;;
    esac
    exit 0
    """)

    for tool <- ["systemctl", "loginctl", "launchctl", "schtasks"],
        do: File.chmod!(Path.join(bin, tool), 0o755)

    log
  end

  @doc "Sets (`true`) or clears a state file of the service manager stand-ins."
  def service_state(log, name, on?) do
    path = Path.join(Path.dirname(log), name)
    if on?, do: File.write!(path, ""), else: File.rm(path)
    log
  end

  @doc "What the service manager stand-ins were asked, one line each."
  def service_calls(log) do
    case File.read(log) do
      {:ok, text} -> String.split(text, "\n", trim: true)
      {:error, :enoent} -> []
    end
  end

  @doc """
  Runs the `service` command (`HalC2.Service`), a word or a list of its words, as the
  scenario's user would from an installed release: the unit goes under their home, and
  the MC resolves its directories from the environment. The output is
  `context.service_output`.
  """
  def service(context, command) do
    context = user(context)
    log = service_manager(context)
    # A command that fails (an unsupported platform, say) says so in its output.
    text =
      case as_release(fn -> HalC2.Service.command(List.wrap(command)) end) do
        {:ok, text} -> text
        {:error, text} -> text
      end

    Map.merge(context, %{service_output: text, service_tools: log})
  end

  @doc "Runs `fun` with the MC's directories resolved as an installed release's."
  def as_release(fun) do
    previous = Application.get_env(:hal_c2, :home)
    Application.put_env(:hal_c2, :home, release_spec())

    try do
      fun.()
    after
      Application.put_env(:hal_c2, :home, previous)
    end
  end

  @doc "The unit a service is defined by, systemd's or launchd's, for `name`."
  def unit_path(context, :systemd, name),
    do: Host.path(context, "~/.config/systemd/user/#{name}")

  def unit_path(context, :launchd, label),
    do: Host.path(context, "~/Library/LaunchAgents/#{label}.plist")

  @doc "The environment a unit sets, as `[{name, value}]` (PATH left out)."
  def unit_env(text) do
    systemd =
      for [_, name, value] <- Regex.scan(~r/^Environment=([A-Z0-9_]+)=(.*)$/m, text),
          do: {name, String.trim(value, "\"")}

    launchd =
      for [_, name, value] <-
            Regex.scan(~r{<key>([A-Z0-9_]+)</key>\s*<string>([^<]*)</string>}, text),
          do: {name, value}

    Enum.reject(systemd ++ launchd, &(elem(&1, 0) == "PATH"))
  end
end
