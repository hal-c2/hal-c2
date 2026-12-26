defmodule HalC2.ServiceTest do
  # The service manager is chosen through the app env.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias HalC2.Service
  alias HalC2.Test.Storage
  alias HalC2.Test.SystemdUnit

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    bin = Path.join(dir, "bin")
    File.mkdir_p!(bin)
    log = Storage.fake_service_manager(bin)

    env =
      [
        home: Path.join(dir, "mc"),
        # Tests that start an MC leave the port it took behind.
        port: 3790,
        service_platform: {:unix, :linux},
        service_user_home: Path.join(dir, "user"),
        systemctl_command: Path.join(bin, "systemctl"),
        loginctl_command: Path.join(bin, "loginctl")
      ]

    previous = for {key, _} <- env, do: {key, Application.fetch_env(:hal_c2, key)}
    for {key, value} <- env, do: Application.put_env(:hal_c2, key, value)

    on_exit(fn ->
      for {key, value} <- previous do
        case value do
          {:ok, value} -> Application.put_env(:hal_c2, key, value)
          :error -> Application.delete_env(:hal_c2, key)
        end
      end
    end)

    %{log: log}
  end

  test "a platform with no service manager refuses install, restart and uninstall" do
    Application.put_env(:hal_c2, :service_platform, {:unix, :freebsd})
    message = "Background services are supported on Linux (systemd), macOS and Windows only."
    assert Service.install() == {:error, message}
    assert Service.restart() == {:error, message}
    assert Service.uninstall() == {:error, message}
  end

  test "lingering that is only switched off is switched on before the service changes",
       %{log: log} do
    assert {:ok, %{"current" => true, "problems" => []}} = Service.install()

    assert [
             "loginctl enable-linger --no-ask-password " <> _,
             "systemctl --user daemon-reload",
             "systemctl --user enable hal-c2.service",
             "systemctl --user reset-failed hal-c2.service",
             "systemctl --user restart --no-block hal-c2.service"
           ] = Storage.service_calls(log)
  end

  test "a systemd that cannot run user services is refused before anything is written",
       %{log: log} do
    Storage.service_state(log, "no-user-manager", true)
    assert {:error, "[user-manager-unavailable] " <> _} = Service.install()

    Storage.service_state(log, "no-user-manager", false)
    Storage.service_state(log, "no-logind", true)
    assert {:error, "[linger-unavailable] " <> _} = Service.install()

    # Lingering is asked for before giving up on logind (upstream #29923).
    assert ["loginctl enable-linger" <> _] = Storage.service_calls(log)
    refute Service.status()["installed"]
  end

  test "an install where no service can run names the command that runs the MC in a terminal",
       %{log: log, tmp_dir: dir} do
    home = Path.join(dir, "srv")
    run = "\nTo run the MC without a service, keep a terminal open running `"

    Storage.service_state(log, "no-user-manager", true)

    assert {:error, "[user-manager-unavailable] " <> message} =
             Service.command(["install", "--home-dir", home])

    assert String.ends_with?(message, run <> "hal-c2-mc --home-dir #{home}`.")

    # Without logind a terminal would not outlast the session either, so no hint.
    Storage.service_state(log, "no-user-manager", false)
    Storage.service_state(log, "no-logind", true)
    assert {:error, "[linger-unavailable] " <> message} = Service.command(["install"])
    refute message =~ run

    Application.put_env(:hal_c2, :service_platform, {:unix, :freebsd})

    assert Service.command(["install", "--lan", "--home-dir", home]) ==
             {:error,
              "Background services are supported on Linux (systemd), macOS and Windows only." <>
                run <> "HAL_C2_MC_HOST=0.0.0.0 hal-c2-mc --home-dir #{home}`."}

    assert ["loginctl enable-linger" <> _] = Storage.service_calls(log)
    refute File.exists?(home)
  end

  test "status names every problem in the order systemd would hit them", %{log: log} do
    {:ok, _} = Service.install()
    for state <- ~w(linger enabled active), do: Storage.service_state(log, state, false)
    Service.mark_restart_pending("1.4.0")

    assert %{"installed" => true, "current" => false, "problems" => problems} = Service.status()

    assert problems == [
             "linger-disabled",
             "service-disabled",
             "service-stopped",
             "restart-pending"
           ]

    # The service questions are not asked of a user manager that does not answer.
    Storage.service_state(log, "no-user-manager", true)

    assert Service.status()["problems"] ==
             ["user-manager-unavailable", "linger-disabled", "restart-pending"]
  end

  # hal-c2#2826: systemd is told the MC is up only once it holds its home, so a service
  # restarted while another MC holds it stays starting until that one lets go.
  test "a service still starting is not reported stopped", %{log: log} do
    {:ok, _} = Service.install()
    Storage.service_state(log, "active", false)
    Storage.service_state(log, "activating", true)
    assert %{"current" => true, "problems" => []} = Service.status()

    Storage.service_state(log, "activating", false)
    assert "service-stopped" in Service.status()["problems"]
  end

  test "restart starts the installed service again and clears restart-pending", %{log: log} do
    assert {:ok, false} = Service.restart()

    {:ok, _} = Service.install()
    Service.mark_restart_pending("1.4.0")
    assert "restart-pending" in Service.status()["problems"]

    File.rm!(log)
    assert {:ok, "Background service restarted."} = Service.command(["restart"])
    assert "systemctl --user restart --no-block hal-c2.service" in Storage.service_calls(log)
    assert %{"current" => true, "problems" => []} = Service.status()
  end

  # hal-c2#3733: `status` finds a service from before the rename, and `restart` said none was
  # installed.
  describe "a service from before the rename" do
    for {platform, dir, unit} <- [
          {:linux, ".config/systemd/user", "t3code.service"},
          {:darwin, "Library/LaunchAgents", "com.t3tools.t3code.service"},
          {:darwin, "Library/LaunchAgents", "io.github.halc2.halc2.service"}
        ] do
      test "is named by restart, which leaves it alone, on #{platform}: #{unit}",
           %{log: log, tmp_dir: tmp} do
        path = older_unit(unquote(platform), unquote(dir), unquote(unit), log, tmp)

        assert Service.status()["unitPath"] == path
        assert {:error, message} = Service.command(["restart"])

        assert message ==
                 "The background service installed here, #{unquote(unit)} (#{path}), is from T3 Code " <>
                   "or an earlier HAL-C2, so it was left alone. Run `hal-c2-mc install` to replace it."

        assert Service.restart() == {:error, message}
        assert Storage.service_calls(log) == []
        assert File.read!(path) == "ExecStart=/usr/bin/t3 serve\n"

        # Replacing it is what makes the next restart one of this MC's.
        assert {:ok, "Background service updated." <> _} = Service.command(["install"])
        refute File.exists?(path)
        assert {:ok, "Background service restarted."} = Service.command(["restart"])
      end
    end

    test "is replaced for the home the restart was given", %{log: log, tmp_dir: tmp} do
      older_unit(:linux, ".config/systemd/user", "t3code.service", log, tmp)
      home = Path.join(tmp, "a home")

      assert {:error, message} = Service.command(["restart", "--home-dir", home])
      assert message =~ "Run `hal-c2-mc install --home-dir '#{home}'` to replace it."
    end

    # systemd answers for each unit by its name.
    test "is asked about by its own name in status", %{log: log, tmp_dir: tmp} do
      older_unit(:linux, ".config/systemd/user", "t3code.service", log, tmp)
      systemctl = Path.join(tmp, "systemctl-by-unit")

      File.write!(systemctl, """
      #!/bin/sh
      case "$2 $3" in
        "show-environment ") exit 0 ;;
        "is-enabled t3code.service") echo enabled; exit 0 ;;
        "is-active t3code.service") [ -f #{Path.join(tmp, "down")} ] || { echo active; exit 0; } ;;
      esac
      echo inactive; exit 3
      """)

      File.chmod!(systemctl, 0o755)
      Application.put_env(:hal_c2, :systemctl_command, systemctl)
      Storage.service_state(log, "linger", true)

      assert %{"installed" => true, "current" => false, "problems" => []} = Service.status()

      File.touch!(Path.join(tmp, "down"))
      assert %{"problems" => ["service-stopped"]} = status = Service.status()
      assert Service.format_status(status) =~ "`systemctl --user status t3code.service`"
    end
  end

  # A unit this MC did not write, running under the service manager of `platform`.
  defp older_unit(platform, dir, unit, log, tmp) do
    Application.put_env(:hal_c2, :service_platform, {:unix, platform})
    Application.put_env(:hal_c2, :launchctl_command, Path.join([tmp, "bin", "launchctl"]))
    on_exit(fn -> Application.delete_env(:hal_c2, :launchctl_command) end)
    Storage.service_state(log, if(platform == :darwin, do: "loaded", else: "active"), true)

    file = if platform == :darwin, do: unit <> ".plist", else: unit
    path = Path.join([tmp, "user", dir, file])
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, "ExecStart=/usr/bin/t3 serve\n")
    path
  end

  test "a start clears restart-pending only on the version it names or a later one" do
    pending = fn -> "restart-pending" in Service.status()["problems"] end
    {:ok, _} = Service.install()

    Service.mark_restart_pending("1.4.0")
    Service.started("1.3.9")
    assert pending.()
    Service.started("1.4.0")
    refute pending.()

    Service.mark_restart_pending("1.4.0")
    Service.started("1.10.0")
    refute pending.()

    # A marker no version compares with stands only for what is installed, which runs.
    Service.mark_restart_pending("latest")
    Service.started("1.3.0")
    refute pending.()
  end

  # systemd takes the unit as started only once the MC says so (`HalC2.Service.Notify`),
  # which may be after it waited for another MC on its home, however long that runs.
  test "the unit waits for the MC to say it is up" do
    {:ok, %{"unitPath" => path}} = Service.install()
    unit = File.read!(path)

    assert SystemdUnit.values(unit, "Type") == ["notify"]
    assert SystemdUnit.values(unit, "NotifyAccess") == ["all"]
    assert SystemdUnit.values(unit, "TimeoutStartSec") == ["infinity"]
  end

  test "the local network is chosen on each install, and an install without it ends it" do
    {:ok, %{"unitPath" => path, "localNetwork" => true, "current" => true}} =
      Service.install(nil, lan: true)

    assert "HAL_C2_MC_HOST=0.0.0.0" in SystemdUnit.values(File.read!(path), "Environment")

    {:ok, %{"localNetwork" => false, "current" => true}} = Service.install()
    refute File.read!(path) =~ "HAL_C2_MC_HOST"
  end

  test "the port others can reach is the one service.env gives the service" do
    {:ok, _} = Service.install(nil, lan: true)
    assert Service.format_status(Service.status()) =~ "can reach port 3790."

    file = HalC2.Service.Env.path(Application.get_env(:hal_c2, :home))
    File.mkdir_p!(Path.dirname(file))
    File.write!(file, "HAL_C2_MC_PORT=3800\n")
    assert Service.format_status(Service.status()) =~ "can reach port 3800."
  end

  # Upstream #36359: a unit systemd stopped restarting starts again once repaired.
  test "a restart starts a unit systemd throttled", %{log: log} do
    {:ok, _} = Service.install()
    Storage.service_state(log, "active", false)
    Storage.service_state(log, "start-limit-hit", true)

    assert Service.restart() == {:ok, true}
    assert Service.status()["problems"] == []
  end

  describe "an install over a newer version" do
    setup %{tmp_dir: dir} do
      on_exit(fn ->
        :persistent_term.erase({HalC2.Upgrade, :version})
        System.delete_env("RELEASE_ROOT")
      end)

      version("1.4.0")
      {:ok, _} = Service.install()
      version("1.3.0")
      %{root: Path.join(dir, "release")}
    end

    test "is refused with the command that allows it, flags and home kept", %{tmp_dir: dir} do
      home = Path.join(dir, "flagged")
      Application.put_env(:hal_c2, :home, {:mc, home})
      version("1.4.0")
      {:ok, _} = Service.command(["install", "--home-dir", home])
      version("1.3.0")

      assert {:error, message} =
               Service.command(["install", "--lan", "--no-start", "--home-dir", home])

      assert message =~
               "`hal-c2-mc install --home-dir #{home} --lan --no-start --allow-downgrade`"
    end

    # hal-c2#3734: the single-file MC only unpacks beside what is there (`HalC2.SingleFileTest`).
    test "leaves the release as it was until it is allowed", %{root: root} do
      release(root, "1.4.0", ["1.3.0", "1.4.0"])
      before = files(root)

      assert {:error, _} = Service.install()
      assert files(root) == before

      assert {:ok, _} = Service.install(nil, allow_downgrade: true)
      assert File.read!(Path.join(root, "releases/start_erl.data")) == "16.0 1.3.0\n"
      assert File.read!(Path.join(root, "bin/hal-c2-service")) == "1.3.0"
      # The same file, run again, starts what the MC moves to from here.
      assert File.exists?(Path.join(root, "releases/1.3.0.installed"))
    end

    test "is not half done when the launchers cannot go in", %{root: root} do
      release(root, "1.4.0", ["1.3.0", "1.4.0"])
      # A directory where a new launcher goes, which stops root too.
      File.mkdir!(Path.join(root, "bin/hal-c2-service.new"))
      before = files(root)

      assert {:error, "1.3.0 was not installed: " <> _} =
               Service.install(nil, allow_downgrade: true)

      assert files(root) == before
    end

    # The release has moved by then, so "was not installed" would be false.
    for {what, path} <- [
          {"its own marker", "releases/1.3.0.installed"},
          {"a newer version's marker", "releases/1.4.0.installed"},
          {"a launcher", "bin/hal-c2-service"}
        ] do
      test "is done, with a warning, when #{what} cannot be put right after it", %{root: root} do
        release(root, "1.4.0", ["1.3.0", "1.4.0"])
        # A directory in the file's place, which stops root too.
        path = Path.join(root, unquote(path))
        File.rm_rf!(path)
        File.mkdir_p!(path)

        log =
          capture_log(fn ->
            assert {:ok, _} = Service.install(nil, allow_downgrade: true)
          end)

        assert log =~ "1.3.0 starts from now on, but not all is in place: "
        assert File.read!(Path.join(root, "releases/start_erl.data")) == "16.0 1.3.0\n"
      end
    end

    # Else the newer file's `install` would repair the older version, and say it installed.
    test "lets the single file of the newer version move the MC back up", %{root: root} do
      release(root, "1.4.0", ["1.2.0", "1.3.0", "1.4.0"])
      for v <- ["1.2.0", "1.4.0"], do: File.write!(Path.join(root, "releases/#{v}.installed"), "")

      assert {:ok, _} = Service.install(nil, allow_downgrade: true)
      markers = root |> Path.join("releases/*.installed") |> Path.wildcard()
      assert Enum.map(markers, &Path.basename/1) == ["1.2.0.installed", "1.3.0.installed"]
    end

    test "is refused for an update that is pending without touching the release",
         %{root: root} do
      release(root, "9.9.9", ["1.3.0", "1.4.0", "9.9.9"])
      before = files(root)
      outcome = Path.join([HalC2.Paths.data_dir(), "upgrades", "outcome.json"])
      File.mkdir_p!(Path.dirname(outcome))
      File.write!(outcome, ~s({"status":"restarting","targetVersion":"9.9.9"}))

      assert {:error, "A remote update to 9.9.9 is still pending" <> _} =
               Service.install(nil, allow_downgrade: true)

      assert files(root) == before
    end

    # The next start would run another version than the one the install speaks of.
    for broken <- [:missing, :empty, :unwritable] do
      test "says so when the release cannot start on it: start_erl.data #{broken}",
           %{root: root, log: log} do
        release(root, "1.4.0", ["1.3.0", "1.4.0"])
        reason = break(unquote(broken), Path.join(root, "releases/start_erl.data"))
        calls = Storage.service_calls(log)

        assert {:error, message} = Service.install(nil, allow_downgrade: true)
        assert message == "1.3.0 was not installed: #{reason}"
        assert Storage.service_calls(log) == calls
        refute File.exists?(Path.join(root, "releases/1.3.0.installed"))
      end
    end

    test "goes ahead once the service ran the older version, or is removed" do
      # A rollback: the service came up on 1.3.0.
      Service.started("1.3.0")
      assert {:ok, _} = Service.install()

      Service.started("1.4.0")
      assert {:error, _} = Service.install()
      :ok = Service.uninstall()
      assert {:ok, _} = Service.install()
    end

    test "is not refused for a home the service does not serve", %{tmp_dir: dir} do
      other = Path.join(dir, "other")
      Application.put_env(:hal_c2, :home, {:mc, other})
      assert {:ok, _} = Service.install({:mc, other})
    end
  end

  # An update nobody will finish must not stand in the way of the repair.
  test "an install over an update a stopped service never finished goes ahead", %{log: log} do
    {:ok, _} = Service.install()
    outcome = Path.join([HalC2.Paths.data_dir(), "upgrades", "outcome.json"])
    File.mkdir_p!(Path.dirname(outcome))
    File.write!(outcome, ~s({"status":"restarting","targetVersion":"9.9.9"}))

    assert {:error, "A remote update to 9.9.9 is still pending" <> _} = Service.install()
    Storage.service_state(log, "active", false)
    assert {:ok, _} = Service.install()
  end

  # Breaks the file at `start`; what the install says of it.
  defp break(:missing, start) do
    File.rm!(start)
    "could not read file #{inspect(start)}: no such file or directory"
  end

  defp break(:empty, start) do
    File.write!(start, "")
    "#{start} is empty"
  end

  # A directory where the new file goes, which stops root too.
  defp break(:unwritable, start) do
    File.mkdir!(start <> ".new")
    "could not write to file #{inspect(start <> ".new")}: illegal operation on a directory"
  end

  test "a service from before it kept its version runs the version before this one" do
    on_exit(fn -> :persistent_term.erase({HalC2.Upgrade, :version}) end)
    version("1.4.0")
    {:ok, _} = Service.install()

    assert {:ok, %{"stillRunning" => "as it was before"}} = Service.install(nil, start: false)
    File.rm!(Path.join(HalC2.Paths.state_dir(), ".service-version"))

    assert {:ok, %{"stillRunning" => "the version before 1.4.0"}} =
             Service.install(nil, start: false)
  end

  defp version(version), do: HalC2.PersistentTerm.put({HalC2.Upgrade, :version}, version)

  # A release root on `start` with `versions` unpacked in it by their single files, each
  # keeping its launchers, as this MC's own.
  defp release(root, start, versions) do
    for version <- versions do
      bin = Path.join([root, "releases", version, "bin"])
      File.mkdir_p!(bin)
      File.write!(Path.join(bin, "hal-c2-service"), version)
    end

    File.mkdir_p!(Path.join(root, "bin"))
    File.write!(Path.join(root, "bin/hal-c2-service"), start)
    File.write!(Path.join(root, "releases/start_erl.data"), "16.0 #{start}\n")
    System.put_env("RELEASE_ROOT", root)
  end

  defp files(root) do
    for path <- Path.wildcard(Path.join(root, "**")),
        File.regular?(path),
        into: %{},
        do: {path, File.read!(path)}
  end

  test "only install takes --lan, --no-start and --allow-downgrade" do
    for verb <- ~w(status restart uninstall),
        flag <- ~w(--lan --no-start --allow-downgrade) do
      assert {:error, "usage: " <> _} = Service.command([verb, flag])
    end

    refute Service.status()["installed"]
  end

  # The programs a leaving MC kept, under the home it runs on now.
  defp kept_program(thread) do
    {:ok, sub} = HalC2.Subprocess.start(["sh", "-c", "while read l; do :; done"], durable: thread)
    HalC2.Orchestration.Recovery.leaving(true)
    :detached = HalC2.Subprocess.stop(sub)
    HalC2.Orchestration.Recovery.leaving(false)
    {sub.durable.dir, HalC2.Subprocess.os_pid(sub)}
  end

  # systemd reads a single quote as a quote in Environment= and ExecStart=, as it
  # does a double one, so a value with only an apostrophe in it is quoted too.
  describe "a home given as a flag" do
    setup do
      previous = System.get_env("HAL_C2_MC_HOME")

      on_exit(fn ->
        if previous,
          do: System.put_env("HAL_C2_MC_HOME", previous),
          else: System.delete_env("HAL_C2_MC_HOME")
      end)
    end

    # A flag wins over the variables, so the unit keeps the flag and none of them.
    test "goes on the unit's command, which then sets no home variable", %{tmp_dir: dir} do
      flagged = Path.join(dir, "flagged")
      System.put_env("HAL_C2_MC_HOME", Path.join(dir, "from-env"))

      assert {:ok, "Background service installed." <> _} =
               Service.command(["install", "--home-dir", flagged])

      assert %{"current" => true, "unitPath" => path} = Service.status({:mc, flagged})
      unit = File.read!(path)
      assert [exec] = SystemdUnit.values(unit, "ExecStart")
      assert Enum.take(SystemdUnit.exec(exec), -2) == ["--home-dir", flagged]

      refute Enum.any?(SystemdUnit.values(unit, "Environment"), fn raw ->
               elem(SystemdUnit.env(raw), 0) in ["HAL_C2_MC_HOME", "HAL_C2_HOME"]
             end)

      assert {:ok, "Background service: installed\n" <> _} =
               Service.command(["status", "--home-dir", flagged])

      # No flag: `status` reads the home from the unit, so it is not a repair.
      assert {:ok, "Background service: installed\n" <> _} = Service.command(["status"])
    end

    test "status, restart and uninstall without a flag act on the unit's home", %{
      tmp_dir: dir,
      log: log
    } do
      flagged = Path.join(dir, "flagged home's")
      other = Path.join(dir, "other")
      assert {:ok, _} = Service.command(["install", "--home-dir", flagged])
      assert Service.installed_home() == {:mc, flagged}

      # The home the VM had is not the service's.
      Application.put_env(:hal_c2, :home, {:mc, other})
      assert {:ok, "Background service: installed\n" <> _} = Service.command(["status"])
      assert Application.get_env(:hal_c2, :home) == {:mc, flagged}

      # restart clears the marker of the unit's home, not of another.
      File.mkdir_p!(Path.join(flagged, "state"))
      Service.mark_restart_pending("9.9.9")
      Application.put_env(:hal_c2, :home, {:mc, other})
      assert {:ok, "Background service restarted."} = Service.command(["restart"])
      refute File.exists?(Path.join([flagged, "state", ".restart-pending"]))

      assert {:ok, "Background service removed."} = Service.command(["uninstall"])
      assert Service.installed_home() == nil
      assert "systemctl --user disable --now hal-c2.service" in Storage.service_calls(log)
    end

    test "install without a flag does not take the unit's home", %{tmp_dir: dir} do
      flagged = Path.join(dir, "flagged")
      assert {:ok, _} = Service.command(["install", "--home-dir", flagged])
      assert {:ok, _} = Service.command(["install"])
      assert Service.installed_home() == nil
    end

    test "a LaunchAgent's home is read from its ProgramArguments", %{tmp_dir: dir} do
      Application.put_env(:hal_c2, :service_platform, {:unix, :darwin})
      Application.put_env(:hal_c2, :launchctl_command, Path.join([dir, "bin", "launchctl"]))
      on_exit(fn -> Application.delete_env(:hal_c2, :launchctl_command) end)
      flagged = Path.join(dir, "a & <b>")

      assert {:ok, _} = Service.command(["install", "--base-dir", flagged])
      assert Service.installed_home() == {:root, flagged}
    end

    test "is kept in a LaunchAgent too", %{tmp_dir: dir} do
      Application.put_env(:hal_c2, :service_platform, {:unix, :darwin})
      Application.put_env(:hal_c2, :launchctl_command, Path.join([dir, "bin", "launchctl"]))
      on_exit(fn -> Application.delete_env(:hal_c2, :launchctl_command) end)
      flagged = Path.join(dir, "flagged")

      assert {:ok, _} = Service.command(["install", "--base-dir", flagged])
      assert %{"unitPath" => path} = Service.status({:root, flagged})
      assert File.read!(path) =~ "<string>--base-dir</string>\n    <string>#{flagged}</string>"
    end

    test "that cannot be read is refused with the usage", %{tmp_dir: dir} do
      assert {:error, "Give --home-dir or --base-dir, not both.\nusage: " <> _} =
               Service.command(["install", "--home-dir", dir, "--base-dir", dir])

      assert {:error, "usage: " <> _} = Service.command(["install", "--home-dir", dir, "extra"])
    end
  end

  describe "take_home_flags/1" do
    test "take_home_flags/1 takes the flags out of a command's own arguments and sets the home",
         %{tmp_dir: dir} do
      Application.put_env(:hal_c2, :home, :dev)

      assert HalC2.Paths.take_home_flags(["invite", "--tailscale"]) ==
               {:ok, ["invite", "--tailscale"]}

      assert Application.get_env(:hal_c2, :home) == :dev

      assert HalC2.Paths.take_home_flags(["--home-dir", dir, "add", "--title", "T", "x"]) ==
               {:ok, ["add", "--title", "T", "x"]}

      assert Application.get_env(:hal_c2, :home) == {:mc, dir}

      assert HalC2.Paths.take_home_flags(["doctor", "--base-dir=" <> dir, "--fix"]) ==
               {:ok, ["doctor", "--fix"]}

      assert Application.get_env(:hal_c2, :home) == {:root, dir}

      # A switch after the flag is not its directory.
      assert {:error, "--home-dir needs a directory."} =
               HalC2.Paths.take_home_flags(["--home-dir", "--fix"])

      assert {:error, "Give --home-dir or --base-dir, not both."} =
               HalC2.Paths.take_home_flags(["--home-dir", dir, "--base-dir", dir])
    end

    test "leave what follows `--` alone", %{tmp_dir: dir} do
      Application.put_env(:hal_c2, :home, :dev)

      assert HalC2.Paths.take_home_flags(["--home-dir", dir, "rename", "ID", "--", "--home-dir"]) ==
               {:ok, ["rename", "ID", "--", "--home-dir"]}

      assert Application.get_env(:hal_c2, :home) == {:mc, dir}
    end

    test "take a `--flag=dir` whose dir starts with a dash" do
      assert HalC2.Paths.take_home_flags(["--home-dir=-scratch", "status"]) == {:ok, ["status"]}
      assert Application.get_env(:hal_c2, :home) == {:mc, Path.expand("-scratch")}
    end
  end

  describe "the other commands" do
    # `doctor` names the store it looked for: the one in the flag's home.
    test "act on the home a flag names", %{tmp_dir: dir} do
      home = Path.join(dir, "flagged")

      assert {:ok, "No store at " <> path} = HalC2.Doctor.command(["--home-dir", home, "--fix"])
      assert String.starts_with?(path, Path.join(home, "data"))

      assert {:ok, "No store at " <> path} = HalC2.Doctor.command(["--base-dir=" <> home])
      assert String.starts_with?(path, Path.join([home, "data", "elixir"]))
    end

    test "refuse a flag they cannot read, before doing anything", %{tmp_dir: dir} do
      expected = {:error, "Give --home-dir or --base-dir, not both."}
      both = ["--home-dir", dir, "--base-dir", dir]

      assert HalC2.Doctor.command(both) == expected
      assert HalC2.Cluster.Command.command(["status" | both]) == expected
      assert HalC2.OpenShell.Command.command(["status" | both]) == expected
      assert HalC2.ProjectCommand.run(["list" | both]) == expected
      assert HalC2.Pair.command(both) == expected

      assert HalC2.Cluster.Command.command(["--home-dir"]) ==
               {:error, "--home-dir needs a directory."}
    end
  end

  describe "format_status/2" do
    # Repairing without the flag would rewrite the unit onto the usual directories.
    test "repair commands keep the home flag the status was read with" do
      status = %{
        "supported" => true,
        "installed" => true,
        "current" => false,
        "problems" => ["service-disabled", "service-stopped"],
        "localNetwork" => false,
        "unitPath" => "unit",
        "logPath" => "log"
      }

      text = Service.format_status(status, {:mc, "/srv/mc a's"})
      repair = ~S(`hal-c2-mc install --home-dir '/srv/mc a'\''s'`)
      assert length(String.split(text, repair)) == 4
      refute text =~ "`hal-c2-mc install`"

      assert Service.format_status(status, {:root, "/srv/hal-c2"}) =~
               "`hal-c2-mc install --base-dir /srv/hal-c2` to repair it."

      assert Service.format_status(status) =~ "`hal-c2-mc install` to repair it."
    end
  end

  describe "unit_value/2" do
    test "a value with an apostrophe reads back as written" do
      for value <- ["/home/o'brien/hal-c2", "it's", "'", "a'b'c"] do
        assert SystemdUnit.exec(Service.unit_value(value, :exec)) == [value]
        assert SystemdUnit.env("X=" <> Service.unit_value(value, :env)) == {"X", value}
        assert SystemdUnit.path(Service.unit_value(value, :path)) == value
      end
    end
  end

  # Upstream #29923: only a login session sets XDG_RUNTIME_DIR, and logind knows no user
  # without one until they linger.
  describe "a Linux host whose user has no login session" do
    setup %{tmp_dir: dir, log: log} do
      runtime = Path.join([dir, "run", uid()])
      File.mkdir_p!(runtime)
      put_app_env(:runtime_dir_root, Path.join(dir, "run"))
      put_env("XDG_RUNTIME_DIR", nil)
      put_env("SUDO_USER", nil)
      Storage.service_state(log, "no-session", true)
      File.write!(Path.join([dir, "bin", "runtime-dir"]), runtime)
      %{runtime: runtime}
    end

    test "gets the service, with lingering on", %{log: log} do
      assert {:ok, %{"current" => true, "problems" => []}} = Service.install()
      assert ["loginctl enable-linger" <> _ | calls] = Storage.service_calls(log)
      assert List.last(calls) == "systemctl --user restart --no-block hal-c2.service"
    end

    test "keeps the XDG_RUNTIME_DIR it was given", %{runtime: runtime} do
      put_env("XDG_RUNTIME_DIR", runtime <> "-other")
      assert Service.runtime_env() == []
      assert {:error, "[user-manager-unavailable] " <> _} = Service.install()
    end

    test "is refused with no user manager's folder there", %{runtime: runtime} do
      File.rmdir!(runtime)
      assert Service.runtime_env() == []
      assert {:error, "[user-manager-unavailable] " <> _} = Service.install()
    end
  end

  describe "an install that fails" do
    for {platform, unit} <- [linux: "hal-c2.service", darwin: "io.github.halc2.service.plist"] do
      test "starts the service that ran before again, on #{platform}", %{log: log} = context do
        on_platform(unquote(platform), context)
        {:ok, %{"unitPath" => path}} = Service.install()
        assert Path.basename(path) == unquote(unit)
        File.write!(path, File.read!(path) <> "\n<!-- as it was -->")
        before = File.read!(path)

        Storage.service_state(log, "start-fails-once", true)
        assert {:error, message} = Service.install()
        assert message =~ "failed: "
        assert message =~ "The service that was running before was started again."
        assert File.read!(path) == before
        assert "service-stopped" not in Service.status()["problems"]
        assert running?(unquote(platform), log)
      end

      test "leaves a service the user had stopped stopped, on #{platform}",
           %{log: log} = context do
        on_platform(unquote(platform), context)
        {:ok, _} = Service.install()
        for state <- ~w(active loaded), do: Storage.service_state(log, state, false)

        Storage.service_state(log, "start-fails-once", true)
        assert {:error, message} = Service.install()
        refute message =~ "running before"
        refute running?(unquote(platform), log)
      end
    end

    test "says so when the service does not start again either", %{log: log} = context do
      on_platform(:darwin, context)
      {:ok, _} = Service.install()
      Storage.service_state(log, "start-fails", true)
      assert {:error, message} = Service.install()
      assert message =~ "The service that was running before did not start again: `launchctl"
    end

    test "puts back an older service it had replaced", %{log: log, tmp_dir: tmp} do
      path = older_unit(:linux, ".config/systemd/user", "t3code.service", log, tmp)
      Storage.service_state(log, "enabled", true)
      Storage.service_state(log, "start-fails-once", true)

      assert {:error, message} = Service.install()
      assert message =~ "The service that was running before was started again."
      assert File.read!(path) == "ExecStart=/usr/bin/t3 serve\n"
      # Two definitions would run two servers on one home.
      refute File.exists?(Path.join(Path.dirname(path), "hal-c2.service"))

      assert Enum.take(Storage.service_calls(log), -3) == [
               "systemctl --user daemon-reload",
               "systemctl --user enable t3code.service",
               "systemctl --user start --no-block t3code.service"
             ]
    end

    test "runs the task again on Windows", %{log: log} = context do
      on_platform(:win32, context)
      {:ok, _} = Service.install()
      Storage.service_state(log, "start-fails-once", true)
      assert {:error, message} = Service.install()
      assert message =~ "The service that was running before was started again."
      assert running?(:win32, log)
    end

    test "says why when the definition cannot be written", %{tmp_dir: dir} do
      File.mkdir_p!(Path.join(dir, "user/.config/systemd"))
      File.write!(Path.join(dir, "user/.config/systemd/user"), "")
      assert {:error, "Could not write " <> _} = Service.install()
    end
  end

  # Upstream #14361.
  describe "from inside the service" do
    setup %{tmp_dir: dir} do
      # The command's own process stands in for the one the service manager runs.
      File.write!(Path.join([dir, "bin", "main-pid"]), System.pid())
      :ok
    end

    test "a restart says it is under way", %{log: log} do
      assert {:ok, installed} = Service.command(["install"])
      assert installed =~ "The restart is under way."
      File.rm!(log)
      assert {:ok, "The restart is under way." <> _} = Service.command(["restart"])

      assert List.last(Storage.service_calls(log)) ==
               "systemctl --user restart --no-block hal-c2.service"
    end

    test "launchd restarts it from a job that outlives the caller", %{log: log} = context do
      on_platform(:darwin, context)
      {:ok, _} = Service.install(nil, start: false)
      Storage.service_state(log, "loaded", true)
      Storage.service_state(log, "ends-caller", true)
      File.rm(log)

      assert {:ok, "The restart is under way." <> _} = Service.command(["restart"])

      assert ["launchctl submit " <> _, bootout, bootstrap, "launchctl remove " <> job] =
               log |> Storage.service_calls() |> Enum.filter(&(&1 =~ ~r/^launchctl /))

      assert bootout =~ ~r{bootout gui/\d+/io.github.halc2.service$}
      assert bootstrap =~ "bootstrap gui/"
      assert job == "io.github.halc2.service.restart"
      assert running?(:darwin, log)
    end

    test "another process's service is restarted as from any terminal", %{log: log, tmp_dir: dir} do
      {:ok, _} = Service.install()
      # A program of the service's that this command does not run under.
      port = Port.open({:spawn_executable, "/bin/sh"}, args: ["-c", "read _"])
      {:os_pid, pid} = Port.info(port, :os_pid)
      File.write!(Path.join([dir, "bin", "main-pid"]), "#{pid}")
      assert {:ok, "Background service restarted."} = Service.command(["restart"])
      Port.close(port)
      assert running?(:linux, log)
    end
  end

  test "the service searches the installer's PATH, then where providers are installed",
       %{tmp_dir: dir} = context do
    put_env("PATH", Path.join(dir, "tools") <> ":" <> System.get_env("PATH"))
    first = Path.join(dir, "tools")
    home = Path.join(dir, "user")

    for platform <- [:linux, :darwin] do
      on_platform(platform, context)
      {:ok, %{"unitPath" => path}} = Service.install()

      [_, folders] =
        Regex.run(~r{(?:PATH=|<key>PATH</key>\s*<string>)"?([^"\n<]+)}, File.read!(path))

      folders = String.split(folders, ":")
      assert hd(folders) == first
      assert HalC2.LoginShell.provider_folders(home) -- folders == []
      assert folders == Enum.uniq(folders)
    end
  end

  defp on_platform(:win32, context), do: on_platform({:win32, :nt}, "schtasks", context)
  defp on_platform(:darwin, context), do: on_platform({:unix, :darwin}, "launchctl", context)
  defp on_platform(:linux, context), do: on_platform({:unix, :linux}, "systemctl", context)

  defp on_platform(platform, tool, %{tmp_dir: dir}) do
    put_app_env(:service_platform, platform)
    put_app_env(:"#{tool}_command", Path.join([dir, "bin", tool]))
  end

  defp running?(:darwin, log), do: File.exists?(Path.join(Path.dirname(log), "loaded"))
  defp running?(_, log), do: File.exists?(Path.join(Path.dirname(log), "active"))

  defp uid, do: "id" |> System.cmd(["-u"]) |> elem(0) |> String.trim()

  defp put_app_env(key, value) do
    previous = Application.fetch_env(:hal_c2, key)
    Application.put_env(:hal_c2, key, value)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:hal_c2, key, value)
        :error -> Application.delete_env(:hal_c2, key)
      end
    end)
  end

  defp put_env(name, value) do
    previous = System.get_env(name)
    set = &if(&1, do: System.put_env(name, &1), else: System.delete_env(name))
    set.(value)
    on_exit(fn -> set.(previous) end)
  end

  describe "a launchd agent that does not stop" do
    setup %{tmp_dir: dir, log: log} do
      Application.put_env(:hal_c2, :service_platform, {:unix, :darwin})
      Application.put_env(:hal_c2, :launchctl_command, Path.join([dir, "bin", "launchctl"]))
      on_exit(fn -> Application.delete_env(:hal_c2, :launchctl_command) end)

      {:ok, %{"unitPath" => path}} = Service.install()
      # What tells a unit that was written again.
      File.write!(path, File.read!(path) <> "<!-- as it was -->")
      File.rm!(log)
      %{path: path, unit: File.read!(path)}
    end

    @bootout "launchctl bootout gui/"

    for {state, said} <- [
          {"stop-fails", "Boot-out failed: 5: Input/output error"},
          # `print` still has the agent, whatever the exit status says.
          {"boot-out-esrch", "Boot-out failed: 3: No such process"}
        ] do
      test "stops an install, a restart and an uninstall there, with #{state}",
           %{log: log, path: path, unit: unit} do
        Storage.service_state(log, unquote(state), true)
        Service.mark_restart_pending("99.0.0")

        for {name, run} <- [
              install: &Service.install/0,
              restart: &Service.restart/0,
              uninstall: &Service.uninstall/0
            ] do
          assert {^name, {:error, message}} = {name, run.()}
          assert message =~ "`" <> @bootout
          assert message =~ unquote(said)
          assert {name, File.read(path)} == {name, {:ok, unit}}
          # Nothing was asked after it.
          assert {^name, [@bootout <> _]} = {name, Storage.service_calls(log)}
          assert "restart-pending" in Service.status()["problems"]
          File.rm!(log)
        end
      end
    end

    test "one launchd does not have is no failure", %{log: log, path: path, unit: unit} do
      Storage.service_state(log, "loaded", false)
      assert {:ok, true} = Service.restart()
      Storage.service_state(log, "loaded", false)
      assert {:ok, %{"installed" => true}} = Service.install()
      refute File.read!(path) == unit
      Storage.service_state(log, "loaded", false)
      assert :ok = Service.uninstall()
      refute File.exists?(path)
    end

    test "an install that starts nothing leaves the agent that runs alone",
         %{log: log, path: path, unit: unit} do
      Storage.service_state(log, "stop-fails", true)
      assert {:ok, _} = Service.install(nil, start: false)
      refute File.read!(path) == unit
      refute File.exists?(log)
    end
  end

  describe "uninstall" do
    setup %{tmp_dir: dir} do
      Application.put_env(:hal_c2, :durable_programs, true)
      on_exit(fn -> Application.put_env(:hal_c2, :durable_programs, false) end)
      %{other: Path.join(dir, "other")}
    end

    test "stops the programs of the home the unit ran on, not this command's",
         %{tmp_dir: dir, other: other} do
      {:ok, _} = Service.install()
      {service_dir, service_pid} = kept_program("t1")

      # The command runs on another home, where an MC in the foreground keeps its own.
      Application.put_env(:hal_c2, :home, other)
      {own_dir, own_pid} = kept_program("t2")

      assert {:ok, "Background service removed."} = Service.command(["uninstall"])
      refute File.exists?(service_dir)
      assert HalC2.Subprocess.Orphans.gone?(service_pid)
      assert HalC2.Subprocess.Durable.attachable?(own_dir)
      refute HalC2.Subprocess.Orphans.gone?(own_pid)

      HalC2.Subprocess.Durable.stop(own_dir)
      assert String.starts_with?(service_dir, Path.join(dir, "mc"))
    end

    test "reads the home from a LaunchAgent too", %{tmp_dir: dir, other: other} do
      Application.put_env(:hal_c2, :service_platform, {:unix, :darwin})
      Application.put_env(:hal_c2, :launchctl_command, Path.join([dir, "bin", "launchctl"]))
      on_exit(fn -> Application.delete_env(:hal_c2, :launchctl_command) end)

      {:ok, %{"unitPath" => path}} = Service.install()
      assert String.ends_with?(path, ".plist")
      {service_dir, service_pid} = kept_program("t1")
      Application.put_env(:hal_c2, :home, other)

      assert {:ok, "Background service removed."} = Service.command(["uninstall"])
      refute File.exists?(service_dir)
      assert HalC2.Subprocess.Orphans.gone?(service_pid)
    end

    # systemd expands `%` in a unit's log path; uninstall reads the home back from it.
    test "finds a home with systemd's special characters in its path",
         %{tmp_dir: dir, other: other} do
      Application.put_env(:hal_c2, :home, Path.join(dir, "mc %i dir"))
      {:ok, %{"unitPath" => path}} = Service.install()
      unit = File.read!(path)

      for key <- ["StandardOutput", "StandardError"] do
        assert ["append:" <> log] = SystemdUnit.values(unit, key)

        assert SystemdUnit.path(log) ==
                 Path.join([HalC2.Paths.state_dir(), "logs", "boot-service.log"])
      end

      {service_dir, service_pid} = kept_program("t1")
      Application.put_env(:hal_c2, :home, other)

      assert {:ok, "Background service removed."} = Service.command(["uninstall"])
      refute File.exists?(service_dir)
      assert HalC2.Subprocess.Orphans.gone?(service_pid)
    end

    test "with no unit installed stops nothing", %{log: log} do
      {own_dir, own_pid} = kept_program("t1")

      assert {:ok, "Background service removed."} = Service.command(["uninstall"])
      assert HalC2.Subprocess.Durable.attachable?(own_dir)
      refute HalC2.Subprocess.Orphans.gone?(own_pid)
      refute File.exists?(log)

      HalC2.Subprocess.Durable.stop(own_dir)
    end

    test "a unit systemd does not have is removed, and one it cannot stop is not", %{log: log} do
      {:ok, %{"unitPath" => path}} = Service.install()
      Storage.service_state(log, "disable-fails", true)

      assert {:error, "`systemctl --user disable --now hal-c2.service` failed" <> _} =
               Service.uninstall()

      assert File.exists?(path)

      # Running without a file systemd can find: it has not stopped.
      Storage.service_state(log, "no-unit", true)
      assert {:error, _} = Service.uninstall()
      assert File.exists?(path)

      Storage.service_state(log, "active", false)
      assert :ok = Service.uninstall()
      refute File.exists?(path)
    end

    # T3 Code's units, and the Node server's, kept no programs through a restart.
    test "a unit that names no home, as T3 Code's did, stops nothing" do
      {:ok, %{"unitPath" => path}} = Service.install()
      File.write!(path, String.replace(File.read!(path), ~r/^StandardOutput=.*$/m, ""))
      {own_dir, own_pid} = kept_program("t1")

      assert {:ok, "Background service removed."} = Service.command(["uninstall"])

      refute HalC2.Subprocess.Orphans.gone?(own_pid)
      HalC2.Subprocess.Durable.stop(own_dir)
    end
  end
end
